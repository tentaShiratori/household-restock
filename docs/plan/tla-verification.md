# TLA+ による補充ワークフローの検証

**次の一手:** リポジトリ根で `./scripts/check-tla.sh` を実行する。  
期待末尾: `OK: TLA+ モデル検査完了（本番は違反 0、壊れた変種は期待どおり失敗。AWS 未接続）`

この文書は、TLA+ / TLC を入れた理由、実コードとの対応、検証する性質、モデルの境界を残す。  
AWS への接続・デプロイはしない。モデル検査の成功は、AWS 上の業務確認の代わりにはならない。

関連: [formal/tla/README.md](../../formal/tla/README.md)、[v0.5.0-design.md](v0.5.0-design.md)、[why-step-functions.md](why-step-functions.md)

## 1. なぜ TLA+ を入れるか

補充は、占有・承認・注文 Retry・到着・補償が条件付き書き込みでつながる。単体テストは関数単位の条件を見る。ASL ガード試験は JSON の形を見る。どちらも、イベントの交錯（同時到着、再試行、重複通知）を全部は辿らない。

TLC は、有界モデルの到達可能状態をすべて辿る。狙いは次の 3 点。

1. 同じ品目で補充が同時に 2 本走らないこと
2. 到着通知が重なっても在庫加算が 1 回であること
3. 拒否・timeout・注文失敗・未着のあと、LOCK が残り続けないこと

## 2. 設計判断

| 判断 | 採用 | 理由 |
| --- | --- | --- |
| 置き場 | `formal/tla/` | 実装コードと分け、検査対象の仕様だと分かるようにする |
| モデルの大きさ | 品目 1、Stream イベント 2 | 占有の競合と同一イベントの再処理を出しつつ、数秒で全探索する |
| 忠実さ | ASL のステート名と DynamoDB 条件をアクション名に残す | 反例のステップを実行履歴と突き合わせる |
| `Next` | 名前付きアクションの論理和 | TLC のトレースでステップ名が読める |
| 終端 | `Terminating` の自己ループ | 正常終了をデッドロックと誤検出しない |
| 壊れた変種 | `Bug*` 定数を cfg で切り替える | 本番モデルは変えず、検査が落ちることを再現する |
| Java | `mise.toml` の Temurin 21.0.13.1+2.0.LTS | 既存のツール責任分界に合わせ、パッチまで固定する |
| TLC | TLA+ Tools 1.8.0 の `tla2tools.jar` + SHA-256 | rolling ではなくタグ付き成果物を使う |
| 実行 | `./scripts/check-tla.sh` を `./scripts/check.sh` に含める | 本番 + 変種でも数秒で終わる |

PlusCal ではなく TLA+ を直接書く。アクション名を ASL / ハンドラの操作に合わせるため。

## 3. 実コードとの対応

| モデル | 実コード |
| --- | --- |
| `stock` | `ITEM#id` / `META` の `stock`（`keys.py`） |
| `lockHolders` / `lockOwner` | `sk=LOCK` の占有行（`occupancy.py`） |
| `rec[e]` | `sk=RESTOCK#<streamEventId>`（`keys.restock_sk`） |
| `StreamDeliver` | `handler.py` + `evaluate.py`（在庫 ≦ しきい値） |
| `AcquireLockOk` / `AcquireLockBusy` | `build_occupancy_put` の条件付き Put。失敗時は起動しない |
| `StartExecNew` | `sfn.start_execution`（実行名は eventID で一意） |
| `PutRestockRequestNew` / `Exists` | ASL `PutRestockRequest` / `AlreadyRecorded` |
| `StoreTokenOk` / `AlreadyTerminal` | `store_token.py` + `approval.may_store_token` |
| `DecideApprove` / `DecideReject` | `decision_api.py` + `approval.apply_decision` |
| `TimeoutFire` / `MarkTimedOut*` | ASL `WaitForApproval` の timeout と `MarkTimedOut` |
| `UnexpectedFail` / `MarkFailed*` | ASL `MarkFailed`（AWAITING / RECORDED のときだけ更新） |
| `MarkOrdering*` | ASL `MarkOrdering`（`APPROVED` → `ORDERING`） |
| `PlaceOrder` | `order_lambda.py` + `order.evaluate_order_attempt` + ASL Retry |
| `MarkShippingWait*` / `WaitForDeliveryDone` | ASL `MarkShippingWait` / `WaitForDelivery` |
| `ChooseArrived` / `ChooseNotArrived` | ASL `ChooseDeliveryOutcome` |
| `ConfirmArrival*` | ASL `ConfirmArrival` |
| `ApplyStockClaim` / `ApplyStockAlready` | ASL `ApplyStock` の `transactWriteItems` と `stock_apply.can_claim_stock_apply` |
| `DuplicateArrival` | 到着通知の重複（`memory_store.notify_arrival`、ASL の再試行） |
| `CancelOrder*` / `CancelRestock*` | `compensation.py` と ASL の補償順 |
| `ReleaseLockOwn` / `ReleaseLockMiss` | ASL `ReleaseLock`（自分の `streamEventId` だけ Delete） |
| `StreamRetry` | 同一 eventID の Streams 再処理。占有は上書き可、実行は 1 本 |

`pc` の値は、ハンドラ位置（`Idle` / `AcquireLock` / `StartExec` / `Skipped`）と ASL ステート名を合わせている。

## 4. 不変条件とユーザー価値

| 性質 | ユーザーにとっての意味 |
| --- | --- |
| 単一占有 | 同じ品目へ注文が二重に走らない |
| 在庫加算の一回性 | 到着通知が 2 回来ても在庫が二重に増えない |
| 補償の冪等 | 取消の再試行で取消が二重にならない |
| 終端での LOCK 解放 | 拒否・timeout・失敗・取消・完了のあと、次の補充を始められる |
| デッドロックなし | 途中状態で処理が止まって LOCK が残る、という行き止まりがない |
| 開始後の終端到達 | 走り始めた補充は、公平に進めば完了・取消・スキップのいずれかで終わる |

補償の順序はコードどおり `CancelOrder` → `CancelRestockRequest` → `ReleaseLock`。モデルは `CancelOrder` の 1 回再試行を許し、フラグが 2 回立たないことを見る。

## 5. 壊れた変種

本番 cfg はすべて `Bug* = FALSE`。次だけを TRUE にした cfg で、TLC が反例を出すことを `./scripts/check-tla.sh` が確認する。

| cfg | 外すもの | 期待する違反 |
| --- | --- | --- |
| `RestockBrokenOccupancy.cfg` | LOCK の条件付き Put | `SingleOccupancy` |
| `RestockBrokenStock.cfg` | `stockApplied` ガード | `StockAppliedAtMostOnce` |
| `RestockBrokenRelease.cfg` | 補償後の LOCK 解放 | `TerminalLockReleased` |

変種が違反を出さない場合、検査スクリプトは失敗する。本番モデルだけが通っても、検査が空振りしていないことの確認にはならない。

## 6. 境界・前提・見ない範囲

前提:

- DynamoDB の条件付き書き込みと `transactWriteItems` は、条件判定と更新が一体である
- Step Functions の Catch は、モデル化した失敗種別だけを次ステートへ送る
- 承認 API は `AWAITING_APPROVAL` のときだけ状態を更新できる
- 品目は 1 つ。キーは `ITEM#id` + `META` / `RESTOCK#` / `LOCK`

見ない範囲:

- AWS 実環境へのデプロイ、IAM、Streams のシャード、ネットワーク分断
- API Gateway と共有秘密、task token の保存場所の秘匿
- 複数品目の同時補充
- 画面操作と e2e
- 実購入・決済（このリポジトリの対象外のまま）

モデルはコードの抽象である。ASL や条件式を変えたら、対応表と `Restock.tla` を直し、`./scripts/check-tla.sh` を再実行する。手順は `.agents/skills/verify-restock-tla/SKILL.md`。

## 7. 実行手順

1. `mise install`
2. `./scripts/check-tla.sh`
3. 本番の状態数と、変種の反例ステップをログで確認する
4. 品質ゲート全体なら `./scripts/check.sh`（TLC を含む）

未検証のまま残るもの: AWS 上の実行履歴、実 timeout 秒、実 Wait 時刻。それらはユーザーが [aws-verify-v1.0.0.md](../aws-verify-v1.0.0.md) で確認する。
