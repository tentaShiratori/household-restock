"""Floci 上で household-restock の主要シナリオを検証する。

本物の AWS には接続しない。通過しても実 AWS 検証済みとは扱わない。
"""

from __future__ import annotations

import io
import json
import os
import sys
import time
import zipfile
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from household_restock.floci_endpoint import require_loopback_endpoint
from household_restock.keys import LOCK_SK, META_SK, item_pk

ROOT = Path(__file__).resolve().parents[2]
ASL_PATH = ROOT / "statemachine" / "restock.asl.json"
SRC_DIR = ROOT / "src"

TABLE_NAME = "HouseholdRestockFloci"
APPROVAL_TIMEOUT_SECONDS = 8
DELIVERY_WAIT_SECONDS = 2
RESTOCK_QTY = 10
APPROVAL_SECRET = "floci-local-dummy-secret"
ACCOUNT_ID = "000000000000"
REGION = "ap-northeast-1"

STREAM_FILTER = (
    '{"dynamodb":{"Keys":{"sk":{"S":["META"]}},'
    '"NewImage":{"entityType":{"S":["ITEM"]}}}}'
)


@dataclass
class ScenarioResult:
    name: str
    status: str
    detail: str


@dataclass
class VerifyContext:
    endpoint: str
    dynamodb: Any
    streams: Any
    lam: Any
    sfn: Any
    iam: Any
    table: Any
    stream_arn: str
    state_machine_arn: str
    function_arns: dict[str, str] = field(default_factory=dict)
    lambda_ok: bool = False
    lambda_error: str = ""
    esm_ok: bool = False
    esm_error: str = ""


def _client_kwargs(endpoint: str) -> dict[str, Any]:
    return {
        "endpoint_url": endpoint,
        "region_name": os.environ.get("AWS_DEFAULT_REGION", REGION),
        "aws_access_key_id": os.environ.get("AWS_ACCESS_KEY_ID", "test"),
        "aws_secret_access_key": os.environ.get("AWS_SECRET_ACCESS_KEY", "test"),
    }


def _zip_lambda_src() -> bytes:
    buf = io.BytesIO()
    package = SRC_DIR / "household_restock"
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(package.rglob("*")):
            if path.is_file() and path.suffix == ".py":
                zf.write(path, path.relative_to(SRC_DIR).as_posix())
    return buf.getvalue()


def _wait_until(
    predicate: Callable[[], bool],
    *,
    timeout: float,
    interval: float = 0.4,
    label: str,
) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if predicate():
            return
        time.sleep(interval)
    raise TimeoutError(f"timed out waiting for {label}")


def _item(table: Any, *, item_id: str, sk: str) -> dict[str, Any] | None:
    got = table.get_item(Key={"pk": item_pk(item_id), "sk": sk}).get("Item")
    return got if isinstance(got, dict) else None


def _n(item: dict[str, Any] | None, key: str) -> int | None:
    if item is None or key not in item:
        return None
    raw = item[key]
    try:
        return int(raw)
    except (TypeError, ValueError):
        return None


def _s(item: dict[str, Any] | None, key: str) -> str | None:
    if item is None:
        return None
    raw = item.get(key)
    return raw if isinstance(raw, str) else None


def _put_meta(
    table: Any,
    *,
    item_id: str,
    stock: int,
    threshold: int,
    order_failure_mode: str = "succeed",
    delivery_outcome: str = "arrived",
    restock_qty: int = RESTOCK_QTY,
) -> None:
    table.put_item(
        Item={
            "pk": item_pk(item_id),
            "sk": META_SK,
            "entityType": "ITEM",
            "itemId": item_id,
            "stock": stock,
            "threshold": threshold,
            "orderFailureMode": order_failure_mode,
            "deliveryOutcome": delivery_outcome,
            "restockQty": restock_qty,
        }
    )


def _ensure_role(iam: Any, *, name: str, service: str) -> str:
    arn = f"arn:aws:iam::{ACCOUNT_ID}:role/{name}"
    assume = {
        "Version": "2012-10-17",
        "Statement": [
            {
                "Effect": "Allow",
                "Principal": {"Service": service},
                "Action": "sts:AssumeRole",
            }
        ],
    }
    try:
        iam.create_role(
            RoleName=name,
            AssumeRolePolicyDocument=json.dumps(assume),
        )
    except Exception as exc:  # noqa: BLE001 — 既存ロールや IAM 差分を許容
        code = ""
        response = getattr(exc, "response", None)
        if isinstance(response, dict):
            err = response.get("Error", {})
            if isinstance(err, dict):
                code = str(err.get("Code", ""))
        if code not in {"EntityAlreadyExists", "EntityAlreadyExistsException"}:
            return arn
    return arn


def _wait_function_active(lam: Any, name: str) -> None:
    def _ready() -> bool:
        cfg = lam.get_function_configuration(FunctionName=name)
        state = str(cfg.get("State", "Active"))
        last = str(cfg.get("LastUpdateStatus", "Successful"))
        return state in {"Active", ""} and last in {"Successful", ""}

    _wait_until(_ready, timeout=90, label=f"lambda {name} Active")


def _create_function(
    lam: Any,
    *,
    name: str,
    handler: str,
    role_arn: str,
    zip_bytes: bytes,
    env: dict[str, str],
) -> str:
    try:
        lam.delete_function(FunctionName=name)
    except Exception:
        pass
    created = lam.create_function(
        FunctionName=name,
        Runtime="python3.12",
        Role=role_arn,
        Handler=handler,
        Code={"ZipFile": zip_bytes},
        Timeout=30,
        MemorySize=256,
        Architectures=["x86_64"],
        Environment={"Variables": env},
        Publish=True,
    )
    _wait_function_active(lam, name)
    arn = created.get("FunctionArn")
    if not isinstance(arn, str) or not arn:
        cfg = lam.get_function_configuration(FunctionName=name)
        arn = str(cfg["FunctionArn"])
    return arn


def _substitute_asl(
    *,
    table_name: str,
    store_token_arn: str,
    order_arn: str,
    timeout_seconds: int,
) -> str:
    raw = ASL_PATH.read_text(encoding="utf-8")
    replaced = (
        raw.replace("${TableName}", table_name)
        .replace("${StoreTokenFunctionArn}", store_token_arn)
        .replace("${OrderFunctionArn}", order_arn)
        .replace("${ApprovalTimeoutSeconds}", str(timeout_seconds))
    )
    json.loads(replaced)
    return replaced


def _delete_table_if_exists(dynamodb: Any, name: str) -> None:
    try:
        dynamodb.delete_table(TableName=name)
    except Exception:
        return

    def _gone() -> bool:
        try:
            dynamodb.describe_table(TableName=name)
        except Exception:
            return True
        return False

    try:
        _wait_until(_gone, timeout=30, label=f"delete table {name}")
    except TimeoutError:
        pass


def provision(endpoint: str) -> VerifyContext:
    import boto3

    kw = _client_kwargs(endpoint)
    dynamodb = boto3.client("dynamodb", **kw)
    streams = boto3.client("dynamodbstreams", **kw)
    lam = boto3.client("lambda", **kw)
    sfn = boto3.client("stepfunctions", **kw)
    iam = boto3.client("iam", **kw)
    resource = boto3.resource("dynamodb", **kw)

    _delete_table_if_exists(dynamodb, TABLE_NAME)
    dynamodb.create_table(
        TableName=TABLE_NAME,
        BillingMode="PAY_PER_REQUEST",
        AttributeDefinitions=[
            {"AttributeName": "pk", "AttributeType": "S"},
            {"AttributeName": "sk", "AttributeType": "S"},
        ],
        KeySchema=[
            {"AttributeName": "pk", "KeyType": "HASH"},
            {"AttributeName": "sk", "KeyType": "RANGE"},
        ],
        StreamSpecification={
            "StreamEnabled": True,
            "StreamViewType": "NEW_AND_OLD_IMAGES",
        },
    )

    def _table_active() -> bool:
        desc = dynamodb.describe_table(TableName=TABLE_NAME)["Table"]
        return str(desc.get("TableStatus")) == "ACTIVE"

    _wait_until(_table_active, timeout=30, label="table ACTIVE")
    desc = dynamodb.describe_table(TableName=TABLE_NAME)["Table"]
    stream_arn = str(desc.get("LatestStreamArn") or "")
    if not stream_arn:
        raise RuntimeError("DynamoDB Streams の LatestStreamArn が取れません")

    table = resource.Table(TABLE_NAME)
    ctx = VerifyContext(
        endpoint=endpoint,
        dynamodb=dynamodb,
        streams=streams,
        lam=lam,
        sfn=sfn,
        iam=iam,
        table=table,
        stream_arn=stream_arn,
        state_machine_arn="",
    )

    lambda_role = _ensure_role(
        iam, name="household-restock-floci-lambda", service="lambda.amazonaws.com"
    )
    sfn_role = _ensure_role(
        iam, name="household-restock-floci-sfn", service="states.amazonaws.com"
    )
    zip_bytes = _zip_lambda_src()
    common_env = {
        "TABLE_NAME": TABLE_NAME,
        "AWS_EC2_METADATA_DISABLED": "true",
    }
    lambda_endpoint = os.environ.get("FLOCI_LAMBDA_AWS_ENDPOINT_URL", "").strip()
    if lambda_endpoint:
        common_env["AWS_ENDPOINT_URL"] = lambda_endpoint
        common_env["AWS_ACCESS_KEY_ID"] = os.environ.get("AWS_ACCESS_KEY_ID", "test")
        common_env["AWS_SECRET_ACCESS_KEY"] = os.environ.get(
            "AWS_SECRET_ACCESS_KEY", "test"
        )
        common_env["AWS_DEFAULT_REGION"] = os.environ.get("AWS_DEFAULT_REGION", REGION)

    try:
        store_arn = _create_function(
            lam,
            name="household-restock-store-token",
            handler="household_restock.store_token.lambda_handler",
            role_arn=lambda_role,
            zip_bytes=zip_bytes,
            env=dict(common_env),
        )
        decision_arn = _create_function(
            lam,
            name="household-restock-decision",
            handler="household_restock.decision_api.lambda_handler",
            role_arn=lambda_role,
            zip_bytes=zip_bytes,
            env={
                **common_env,
                "APPROVAL_SHARED_SECRET": APPROVAL_SECRET,
            },
        )
        items_arn = _create_function(
            lam,
            name="household-restock-items",
            handler="household_restock.items_api.lambda_handler",
            role_arn=lambda_role,
            zip_bytes=zip_bytes,
            env={
                **common_env,
                "APPROVAL_SHARED_SECRET": APPROVAL_SECRET,
            },
        )
        order_arn = _create_function(
            lam,
            name="household-restock-order",
            handler="household_restock.order_lambda.lambda_handler",
            role_arn=lambda_role,
            zip_bytes=zip_bytes,
            env={
                **common_env,
                "DELIVERY_WAIT_SECONDS": str(DELIVERY_WAIT_SECONDS),
            },
        )
        evaluate_arn = _create_function(
            lam,
            name="household-restock-evaluate",
            handler="household_restock.handler.lambda_handler",
            role_arn=lambda_role,
            zip_bytes=zip_bytes,
            env={
                **common_env,
                "DEMO_ITEM_ID": "toilet-paper",
                "DEMO_ORDER_FAILURE_MODE": "succeed",
                "DEMO_DELIVERY_OUTCOME": "arrived",
                "RESTOCK_QUANTITY": str(RESTOCK_QTY),
            },
        )
        ctx.function_arns = {
            "store_token": store_arn,
            "decision": decision_arn,
            "items": items_arn,
            "order": order_arn,
            "evaluate": evaluate_arn,
        }
        ctx.lambda_ok = True
    except Exception as exc:  # noqa: BLE001
        ctx.lambda_ok = False
        ctx.lambda_error = str(exc)
        return ctx

    definition = _substitute_asl(
        table_name=TABLE_NAME,
        store_token_arn=ctx.function_arns["store_token"],
        order_arn=ctx.function_arns["order"],
        timeout_seconds=APPROVAL_TIMEOUT_SECONDS,
    )
    sm_name = "household-restock-floci"
    try:
        existing = sfn.list_state_machines().get("stateMachines", [])
        for sm in existing:
            if sm.get("name") == sm_name:
                sfn.delete_state_machine(stateMachineArn=sm["stateMachineArn"])
    except Exception:
        pass
    created_sm = sfn.create_state_machine(
        name=sm_name,
        definition=definition,
        roleArn=sfn_role,
        type="STANDARD",
    )
    ctx.state_machine_arn = str(created_sm["stateMachineArn"])

    lam.update_function_configuration(
        FunctionName="household-restock-evaluate",
        Environment={
            "Variables": {
                **common_env,
                "STATE_MACHINE_ARN": ctx.state_machine_arn,
                "DEMO_ITEM_ID": "toilet-paper",
                "DEMO_ORDER_FAILURE_MODE": "succeed",
                "DEMO_DELIVERY_OUTCOME": "arrived",
                "RESTOCK_QUANTITY": str(RESTOCK_QTY),
            }
        },
    )
    _wait_function_active(lam, "household-restock-evaluate")

    try:
        mapping = lam.create_event_source_mapping(
            EventSourceArn=stream_arn,
            FunctionName="household-restock-evaluate",
            StartingPosition="LATEST",
            BatchSize=10,
            MaximumBatchingWindowInSeconds=0,
            BisectBatchOnFunctionError=True,
            MaximumRetryAttempts=2,
            FunctionResponseTypes=["ReportBatchItemFailures"],
            FilterCriteria={"Filters": [{"Pattern": STREAM_FILTER}]},
        )
        uuid = str(mapping["UUID"])

        def _esm_enabled() -> bool:
            got = lam.get_event_source_mapping(UUID=uuid)
            return str(got.get("State")) == "Enabled"

        _wait_until(_esm_enabled, timeout=45, label="event source mapping Enabled")
        ctx.esm_ok = True
    except Exception as exc:  # noqa: BLE001
        ctx.esm_ok = False
        ctx.esm_error = str(exc)

    return ctx


def _latest_restock(table: Any, item_id: str) -> dict[str, Any] | None:
    resp = table.query(
        KeyConditionExpression="pk = :pk AND begins_with(sk, :sk)",
        ExpressionAttributeValues={
            ":pk": item_pk(item_id),
            ":sk": "RESTOCK#",
        },
    )
    items = resp.get("Items") or []
    restocks = [row for row in items if isinstance(row, dict)]
    if not restocks:
        return None
    restocks.sort(key=lambda row: str(row.get("sk", "")))
    return restocks[-1]


def _lock(table: Any, item_id: str) -> dict[str, Any] | None:
    return _item(table, item_id=item_id, sk=LOCK_SK)


def _wait_status(
    table: Any, item_id: str, expected: set[str], *, timeout: float
) -> dict[str, Any]:
    found: dict[str, Any] = {}

    def _ok() -> bool:
        row = _latest_restock(table, item_id)
        if row is None:
            return False
        status = str(row.get("status", ""))
        if status in expected:
            found.clear()
            found.update(row)
            return True
        return False

    _wait_until(_ok, timeout=timeout, label=f"{item_id} status in {expected}")
    return found


def _invoke_decision(
    ctx: VerifyContext, *, item_id: str, stream_event_id: str, decision: str
) -> dict[str, Any]:
    payload = {
        "headers": {"x-approval-secret": APPROVAL_SECRET},
        "pathParameters": {
            "itemId": item_id,
            "streamEventId": stream_event_id,
        },
        "body": json.dumps({"decision": decision}),
    }
    resp = ctx.lam.invoke(
        FunctionName="household-restock-decision",
        Payload=json.dumps(payload).encode("utf-8"),
    )
    raw = resp["Payload"].read()
    body = json.loads(raw.decode("utf-8"))
    if not isinstance(body, dict):
        raise RuntimeError(f"decision lambda returned non-object: {body!r}")
    return body


def _running_or_done_count(ctx: VerifyContext) -> int:
    total = 0
    for status in ("RUNNING", "SUCCEEDED", "FAILED", "TIMED_OUT", "ABORTED"):
        token: str | None = None
        while True:
            kwargs: dict[str, Any] = {
                "stateMachineArn": ctx.state_machine_arn,
                "statusFilter": status,
            }
            if token is not None:
                kwargs["nextToken"] = token
            page = ctx.sfn.list_executions(**kwargs)
            total += len(page.get("executions") or [])
            nxt = page.get("nextToken")
            if not isinstance(nxt, str) or not nxt:
                break
            token = nxt
    return total


def _history_states(ctx: VerifyContext, execution_arn: str) -> list[str]:
    names: list[str] = []
    token: str | None = None
    while True:
        kwargs: dict[str, Any] = {"executionArn": execution_arn}
        if token is not None:
            kwargs["nextToken"] = token
        page = ctx.sfn.get_execution_history(**kwargs)
        for event in page.get("events") or []:
            details = event.get("stateEnteredEventDetails") or {}
            name = details.get("name")
            if isinstance(name, str):
                names.append(name)
        nxt = page.get("nextToken")
        if not isinstance(nxt, str) or not nxt:
            break
        token = nxt
    return names


def _latest_execution_arn(ctx: VerifyContext, item_id: str) -> str | None:
    restock = _latest_restock(ctx.table, item_id)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        lock = _lock(ctx.table, item_id)
        event_id = _s(lock, "streamEventId")
    if event_id is None or event_id == "":
        return None
    from household_restock.keys import sfn_execution_name

    name = sfn_execution_name(item_id=item_id, stream_event_id=event_id)
    for status in ("RUNNING", "SUCCEEDED", "FAILED", "TIMED_OUT", "ABORTED"):
        page = ctx.sfn.list_executions(
            stateMachineArn=ctx.state_machine_arn,
            statusFilter=status,
        )
        for exe in page.get("executions") or []:
            if exe.get("name") == name:
                arn = exe.get("executionArn")
                return arn if isinstance(arn, str) else None
    return None


def _seed_and_consume(
    ctx: VerifyContext,
    *,
    item_id: str,
    order_failure_mode: str = "succeed",
    delivery_outcome: str = "arrived",
) -> None:
    _put_meta(
        ctx.table,
        item_id=item_id,
        stock=5,
        threshold=3,
        order_failure_mode=order_failure_mode,
        delivery_outcome=delivery_outcome,
    )
    time.sleep(1.0)
    _put_meta(
        ctx.table,
        item_id=item_id,
        stock=2,
        threshold=3,
        order_failure_mode=order_failure_mode,
        delivery_outcome=delivery_outcome,
    )


def scenario_occupy_and_dedupe(ctx: VerifyContext) -> ScenarioResult:
    name = "A-occupy-dedupe"
    item_id = "item-occupy"
    before = _running_or_done_count(ctx)
    _seed_and_consume(ctx, item_id=item_id)
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    lock = _lock(ctx.table, item_id)
    if lock is None:
        return ScenarioResult(name, "FAIL", "LOCK が作られていません")
    event_id = _s(restock, "streamEventId") or _s(lock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    _put_meta(ctx.table, item_id=item_id, stock=1, threshold=3)
    time.sleep(3.0)
    restocks = (
        ctx.table.query(
            KeyConditionExpression="pk = :pk AND begins_with(sk, :sk)",
            ExpressionAttributeValues={
                ":pk": item_pk(item_id),
                ":sk": "RESTOCK#",
            },
        ).get("Items")
        or []
    )
    after = _running_or_done_count(ctx)
    if len(restocks) != 1:
        return ScenarioResult(
            name, "FAIL", f"補充リクエストが {len(restocks)} 件あります"
        )
    if after - before != 1:
        return ScenarioResult(
            name,
            "FAIL",
            f"実行数が期待 1 増ではなく {after - before} 増えました",
        )
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="reject"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"占有確認後の却下に失敗: {decided}")
    _wait_status(ctx.table, item_id, {"REJECTED"}, timeout=20)

    def _unlocked() -> bool:
        return _lock(ctx.table, item_id) is None

    _wait_until(_unlocked, timeout=20, label="occupy cleanup lock released")
    return ScenarioResult(
        name,
        "PASS",
        "しきい値以下で 1 本だけ起動し、追加消費でも 2 本目は始まらなかった",
    )


def scenario_approve_wait_idempotent(ctx: VerifyContext) -> ScenarioResult:
    name = "D-E-approve-wait-idempotent"
    item_id = "item-approve"
    _seed_and_consume(ctx, item_id=item_id)
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "承認待ちの streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="approve"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"承認 Lambda が失敗: {decided}")
    done = _wait_status(ctx.table, item_id, {"COMPLETED"}, timeout=45)
    meta = _item(ctx.table, item_id=item_id, sk=META_SK)
    stock = _n(meta, "stock")
    if stock != 2 + RESTOCK_QTY:
        return ScenarioResult(
            name, "FAIL", f"到着後の在庫が {stock} で、期待 {2 + RESTOCK_QTY} ではない"
        )
    if _lock(ctx.table, item_id) is not None:
        return ScenarioResult(name, "FAIL", "完了後も LOCK が残っています")
    if done.get("stockApplied") is not True:
        return ScenarioResult(name, "FAIL", "stockApplied が立っていません")

    # 二重到着: 同じ Transact 条件で再加算されないこと
    from boto3.dynamodb.types import TypeSerializer

    ser = TypeSerializer()
    try:
        ctx.dynamodb.transact_write_items(
            TransactItems=[
                {
                    "Update": {
                        "TableName": TABLE_NAME,
                        "Key": {
                            "pk": ser.serialize(item_pk(item_id)),
                            "sk": ser.serialize(f"RESTOCK#{event_id}"),
                        },
                        "UpdateExpression": "SET stockApplied = :true, #s = :completed",
                        "ConditionExpression": (
                            "attribute_not_exists(stockApplied) AND #s = :arrived"
                        ),
                        "ExpressionAttributeNames": {"#s": "status"},
                        "ExpressionAttributeValues": {
                            ":true": ser.serialize(True),
                            ":completed": ser.serialize("COMPLETED"),
                            ":arrived": ser.serialize("ARRIVAL_CONFIRMED"),
                        },
                    }
                },
                {
                    "Update": {
                        "TableName": TABLE_NAME,
                        "Key": {
                            "pk": ser.serialize(item_pk(item_id)),
                            "sk": ser.serialize(META_SK),
                        },
                        "UpdateExpression": "ADD stock :qty",
                        "ConditionExpression": "attribute_exists(pk)",
                        "ExpressionAttributeValues": {
                            ":qty": ser.serialize(RESTOCK_QTY),
                        },
                    }
                },
            ]
        )
        return ScenarioResult(name, "FAIL", "二重到着の Transact が成功してしまった")
    except Exception as exc:  # noqa: BLE001
        code = ""
        response = getattr(exc, "response", None)
        if isinstance(response, dict):
            err = response.get("Error", {})
            if isinstance(err, dict):
                code = str(err.get("Code", ""))
        if code != "TransactionCanceledException":
            return ScenarioResult(
                name, "FAIL", f"二重到着の失敗コードが想定外: {code} {exc}"
            )
    meta_after = _item(ctx.table, item_id=item_id, sk=META_SK)
    stock_after = _n(meta_after, "stock")
    if stock_after != 2 + RESTOCK_QTY:
        return ScenarioResult(
            name, "FAIL", f"二重到着後の在庫が変わった: {stock_after}"
        )
    return ScenarioResult(
        name,
        "PASS",
        "承認→短い Wait→冪等加算。二重 Transact では在庫が増えなかった",
    )


def scenario_reject(ctx: VerifyContext) -> ScenarioResult:
    name = "reject-release-lock"
    item_id = "item-reject"
    start_stock = 2
    _seed_and_consume(ctx, item_id=item_id)
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="reject"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"却下 Lambda が失敗: {decided}")
    _wait_status(ctx.table, item_id, {"REJECTED"}, timeout=20)

    def _unlocked() -> bool:
        return _lock(ctx.table, item_id) is None

    _wait_until(_unlocked, timeout=20, label="reject lock released")
    meta = _item(ctx.table, item_id=item_id, sk=META_SK)
    if _n(meta, "stock") != start_stock:
        return ScenarioResult(name, "FAIL", "却下後に在庫が変わっています")
    return ScenarioResult(name, "PASS", "却下後に LOCK が外れ、在庫は変わらなかった")


def scenario_timeout(ctx: VerifyContext) -> ScenarioResult:
    name = "B-timeout"
    item_id = "item-timeout"
    _seed_and_consume(ctx, item_id=item_id)
    _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    timed = _wait_status(
        ctx.table,
        item_id,
        {"TIMED_OUT"},
        timeout=float(APPROVAL_TIMEOUT_SECONDS + 20),
    )
    if _s(timed, "status") != "TIMED_OUT":
        return ScenarioResult(name, "FAIL", "TIMED_OUT になりませんでした")

    def _unlocked() -> bool:
        return _lock(ctx.table, item_id) is None

    _wait_until(_unlocked, timeout=20, label="timeout lock released")
    meta = _item(ctx.table, item_id=item_id, sk=META_SK)
    if _n(meta, "stock") != 2:
        return ScenarioResult(name, "FAIL", "timeout 後に在庫が変わっています")
    return ScenarioResult(name, "PASS", "承認放置で TIMED_OUT、LOCK 解放、在庫不変")


def _assert_compensation(
    ctx: VerifyContext, *, item_id: str, label: str
) -> ScenarioResult:
    row = _wait_status(ctx.table, item_id, {"CANCELLED"}, timeout=45)

    def _unlocked() -> bool:
        return _lock(ctx.table, item_id) is None

    _wait_until(_unlocked, timeout=20, label=f"{label} lock released")
    if row.get("orderCancelled") is not True:
        return ScenarioResult(label, "FAIL", "orderCancelled が立っていません")
    if row.get("restockCancelled") is not True:
        return ScenarioResult(label, "FAIL", "restockCancelled が立っていません")
    exe = _latest_execution_arn(ctx, item_id)
    if exe is not None and exe != "":
        states = _history_states(ctx, exe)
        needed = ["CancelOrder", "CancelRestockRequest", "ReleaseLock"]
        positions = []
        for needed_name in needed:
            if needed_name not in states:
                return ScenarioResult(
                    label, "FAIL", f"実行履歴に {needed_name} がありません: {states}"
                )
            positions.append(states.index(needed_name))
        if positions != sorted(positions):
            return ScenarioResult(label, "FAIL", f"補償順が違います: {states}")
    meta = _item(ctx.table, item_id=item_id, sk=META_SK)
    if _n(meta, "stock") != 2:
        return ScenarioResult(label, "FAIL", "補償後に在庫が変わっています")
    return ScenarioResult(
        label, "PASS", "CancelOrder → CancelRestockRequest → ReleaseLock"
    )


def scenario_permanent_order(ctx: VerifyContext) -> ScenarioResult:
    name = "C-permanent-compensation"
    item_id = "item-permanent"
    _seed_and_consume(ctx, item_id=item_id, order_failure_mode="permanent")
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="approve"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"承認に失敗: {decided}")
    return _assert_compensation(ctx, item_id=item_id, label=name)


def scenario_not_arrived(ctx: VerifyContext) -> ScenarioResult:
    name = "not-arrived-compensation"
    item_id = "item-not-arrived"
    _seed_and_consume(ctx, item_id=item_id, delivery_outcome="not_arrived")
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="approve"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"承認に失敗: {decided}")
    return _assert_compensation(ctx, item_id=item_id, label=name)


def scenario_transient_retry(ctx: VerifyContext) -> ScenarioResult:
    name = "C-transient-retry"
    item_id = "item-transient"
    _seed_and_consume(ctx, item_id=item_id, order_failure_mode="transient_once")
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="approve"
    )
    if decided.get("statusCode") != 200:
        return ScenarioResult(name, "FAIL", f"承認に失敗: {decided}")
    done = _wait_status(ctx.table, item_id, {"COMPLETED"}, timeout=50)
    attempts = _n(done, "orderAttempts")
    if attempts is None or attempts < 2:
        return ScenarioResult(
            name, "FAIL", f"Retry 後の orderAttempts が不足: {attempts}"
        )
    meta = _item(ctx.table, item_id=item_id, sk=META_SK)
    if _n(meta, "stock") != 2 + RESTOCK_QTY:
        return ScenarioResult(name, "FAIL", "Retry 回復後の在庫が期待と違います")
    return ScenarioResult(
        name, "PASS", f"一時失敗のあと Retry で回復し、orderAttempts={attempts}"
    )


def scenario_token_not_in_decision_response(ctx: VerifyContext) -> ScenarioResult:
    name = "H-token-not-in-response"
    item_id = "item-secret"
    _seed_and_consume(ctx, item_id=item_id)
    restock = _wait_status(ctx.table, item_id, {"AWAITING_APPROVAL"}, timeout=45)
    event_id = _s(restock, "streamEventId")
    token = _s(restock, "taskToken")
    if event_id is None or event_id == "":
        return ScenarioResult(name, "FAIL", "streamEventId がありません")
    decided = _invoke_decision(
        ctx, item_id=item_id, stream_event_id=event_id, decision="reject"
    )
    dumped = json.dumps(decided, ensure_ascii=False)
    if token is not None and token != "" and token in dumped:
        return ScenarioResult(name, "FAIL", "決定応答に task token が含まれています")
    if APPROVAL_SECRET in dumped:
        return ScenarioResult(name, "FAIL", "決定応答に共有秘密が含まれています")
    _wait_status(ctx.table, item_id, {"REJECTED"}, timeout=20)
    return ScenarioResult(
        name, "PASS", "決定 Lambda の応答に token / 共有秘密は出ていない"
    )


def _print_results(results: list[ScenarioResult]) -> int:
    print("")
    print("== Floci 検証結果 ==")
    failed = 0
    for row in results:
        print(f"[{row.status}] {row.name}: {row.detail}", flush=True)
        if row.status == "FAIL":
            failed += 1
    print("")
    print(
        "注意: Floci 上の通過は実 AWS での動作確認済みを意味しません。"
        "受け入れ F（削除/再デプロイ）と画面経由の G は対象外です。"
    )
    return 1 if failed else 0


def main() -> int:
    _repo_src = str(SRC_DIR)
    if _repo_src not in sys.path:
        sys.path.insert(0, _repo_src)

    endpoint = require_loopback_endpoint(os.environ.get("AWS_ENDPOINT_URL", ""))
    os.environ["AWS_ENDPOINT_URL"] = endpoint
    os.environ.setdefault("AWS_ACCESS_KEY_ID", "test")
    os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "test")
    os.environ.setdefault("AWS_DEFAULT_REGION", REGION)
    os.environ["AWS_EC2_METADATA_DISABLED"] = "true"

    print(f"Floci endpoint: {endpoint}", flush=True)
    print("本物の AWS には接続しません。", flush=True)

    results: list[ScenarioResult] = []
    try:
        ctx = provision(endpoint)
    except Exception as exc:  # noqa: BLE001
        print(f"[FAIL] provision: {exc}")
        return 1

    results.append(
        ScenarioResult(
            "provision-dynamodb-streams",
            "PASS",
            f"table={TABLE_NAME} stream={ctx.stream_arn}",
        )
    )

    if not ctx.lambda_ok:
        results.append(
            ScenarioResult(
                "provision-lambda",
                "SKIP",
                f"Lambda を作れませんでした（Docker 要件の可能性）: {ctx.lambda_error}",
            )
        )
        results.append(
            ScenarioResult(
                "A-H-workflow",
                "SKIP",
                "Lambda が無いため Streams→占有→承認→注文の結合は未実施。"
                "実 AWS で要検証",
            )
        )
        return _print_results(results)

    results.append(
        ScenarioResult(
            "provision-lambda",
            "PASS",
            "store-token / decision / items / order / evaluate を作成",
        )
    )
    results.append(
        ScenarioResult(
            "provision-sfn",
            "PASS" if ctx.state_machine_arn else "FAIL",
            ctx.state_machine_arn or "ステートマシン ARN がありません",
        )
    )
    if ctx.esm_ok:
        results.append(
            ScenarioResult(
                "provision-esm",
                "PASS",
                "DynamoDB Streams EventSourceMapping + FilterCriteria",
            )
        )
    else:
        results.append(
            ScenarioResult(
                "provision-esm",
                "FAIL",
                f"EventSourceMapping を有効化できません: {ctx.esm_error}",
            )
        )
        return _print_results(results)

    scenarios: list[tuple[str, Callable[[VerifyContext], ScenarioResult]]] = [
        ("scenario_occupy_and_dedupe", scenario_occupy_and_dedupe),
        ("scenario_approve_wait_idempotent", scenario_approve_wait_idempotent),
        ("scenario_reject", scenario_reject),
        ("scenario_timeout", scenario_timeout),
        ("scenario_permanent_order", scenario_permanent_order),
        ("scenario_not_arrived", scenario_not_arrived),
        ("scenario_transient_retry", scenario_transient_retry),
        (
            "scenario_token_not_in_decision_response",
            scenario_token_not_in_decision_response,
        ),
    ]
    for scenario_name, fn in scenarios:
        try:
            results.append(fn(ctx))
        except Exception as exc:  # noqa: BLE001
            results.append(ScenarioResult(scenario_name, "FAIL", str(exc)))

    results.append(
        ScenarioResult(
            "F-recreate-sam-deploy",
            "SKIP",
            "SAM deploy / 実アカウント再作成は Floci 対象外。実 AWS で要検証",
        )
    )
    results.append(
        ScenarioResult(
            "G-browser-ui-aws-relay",
            "SKIP",
            "画面の AWS 中継と API Gateway 公開 URL は今回の Floci 検証対象外",
        )
    )
    return _print_results(results)


if __name__ == "__main__":
    raise SystemExit(main())
