# Floci でローカル検証する

**次の一手:** `./scripts/floci-up.sh` のあと `./scripts/verify-floci.sh` を実行する。終わったら `./scripts/floci-down.sh`。

本物の AWS には接続しない。Floci 上で通っても、受け入れ A〜H の **実 AWS 検証待ち** は変わらない。

`./scripts/check.sh` は Docker / Floci なしで通る品質ゲートのまま残す。Floci 検証は別コマンド。

## 1. 前提

1. README の導入（mise / uv / npm）を済ませる
2. Docker が使えること。Lambda 実行に Docker socket が必要
3. Docker が無い場合はスタンドアロン `floci-aws` でも DynamoDB / Step Functions は起動できる。Lambda は動かない

固定しているもの:

| 項目 | 値 |
| --- | --- |
| 公式イメージ | `floci/floci:2.7.0` |
| スタンドアロン | GitHub Release `2.7.0` の `floci-aws-linux-amd64` / `floci-aws-linux-arm64`（sha256 固定） |
| 待ち受け | `127.0.0.1:4566` |
| 認証 | ダミー（`AWS_ACCESS_KEY_ID=test` / `AWS_SECRET_ACCESS_KEY=test`） |
| リージョン | `ap-northeast-1` |
| テレメトリ | Floci 側の認証トークンは使わない。SAM は `SAM_CLI_TELEMETRY=0` |

## 2. 起動・検証・停止

```bash
./scripts/floci-up.sh
# 期待: OK: Floci 2.7.0 起動 (http://127.0.0.1:4566)

./scripts/verify-floci.sh
# 期待: 業務シナリオが PASS。F と G は SKIP。末尾に「実 AWS での動作確認済みを意味しません」

./scripts/floci-down.sh
# 期待: OK: Floci を停止しました（AWS 本番は未操作）
```

`verify-floci.sh` は Floci が止まっていれば `floci-up.sh` を呼ぶ。

安全ガード: すべての Floci 向けスクリプトは `AWS_ENDPOINT_URL` が `http://localhost:...` または `http://127.0.0.1:...` のときだけ進む。それ以外は即座に終了する。

```bash
AWS_ENDPOINT_URL=http://127.0.0.1:4566 bash scripts/floci-guard.sh
# 期待: OK: AWS_ENDPOINT_URL は loopback です

AWS_ENDPOINT_URL=http://dynamodb.ap-northeast-1.amazonaws.com bash scripts/floci-guard.sh
# 期待: 終了コード 1。本物の AWS へは接続しない
```

## 3. 起動方式

1. 既定は `compose.yaml` の bridge。ポートは `127.0.0.1:4566` だけ公開する
2. 起動後、同じ Docker ネットワーク上の別コンテナから Floci に届くかを見る
3. 届かない環境では host network に切り替える。Lambda も host network で Runtime API（`127.0.0.1:4566`）へ届ける
4. Docker が無いときは Release の `floci-aws` を `.floci/bin/` に置き、sha256 が一致したときだけ起動する

強制する場合:

```bash
FLOCI_NETWORK_MODE=host ./scripts/floci-up.sh
FLOCI_NETWORK_MODE=bridge ./scripts/floci-up.sh
```

## 4. 検証コマンドが作るもの

`template.yaml` / `statemachine/restock.asl.json` / `src/household_restock/` に合わせ、Floci 上へ次を作る。SAM deploy は使わない。

1. DynamoDB テーブル `HouseholdRestockFloci`（Streams: `NEW_AND_OLD_IMAGES`）
2. Lambda 5 つ（evaluate / store-token / decision / items / order）。コードは `src/household_restock/*.py`
3. STANDARD ステートマシン。ASL の `${TableName}` などを Floci 用の値に置換する
4. EventSourceMapping（`LATEST` + FilterCriteria: `sk=META` かつ `entityType=ITEM`）

検証用に承認 timeout は 8 秒、配送 Wait は 2 秒に短縮する。本番テンプレートの既定（300 秒 / 60 秒）は変えない。

## 5. 受け入れ A〜H と Floci の範囲

| # | 条件 | Floci での扱い |
| --- | --- | --- |
| A | しきい値以下で 1 本。さらに減らしても 2 本目なし | `verify-floci.sh` で確認する |
| B | 承認放置 → timeout。在庫不変 | 同上（timeout 8 秒） |
| C | 一時失敗は Retry。継続失敗は補償 | 同上 |
| D | 到着を 2 回扱っても加算は 1 回 | 同上（完了後に同じ Transact 条件を再実行） |
| E | Wait のあと再開 | 同上（Wait 2 秒） |
| F | 削除 / 再デプロイで再現 | **Floci 対象外。実 AWS で要検証**（SAM deploy しない） |
| G | 最小画面から一覧・更新・承認 | **Floci 対象外。実 AWS で要検証**（API Gateway 公開 URL と画面の AWS 中継は見ない） |
| H | 秘密・task token が応答に出ない | 決定 Lambda の応答だけ確認する。ブラウザ経路は実 AWS / 画面検証待ち |

却下時の LOCK 解放と、未到着時の補償（CancelOrder → CancelRestockRequest → ReleaseLock）も同じコマンドで見る。

## 6. この環境で実測したこと

実施日: 2026-12-23。実施場所: この作業 VM（Docker 29.1.3、公式イメージ `floci/floci:2.7.0`）。本物の AWS には接続していない。

通ったもの:

- provision: DynamoDB + Streams、Lambda 5 つ、ステートマシン、EventSourceMapping + FilterCriteria
- A 占有と重複抑止
- 承認 → 短い Wait → 冪等加算。二重 Transact では在庫が増えない（D / E）
- 却下後の LOCK 解放
- B timeout
- C 継続失敗の補償、一時失敗の Retry（`orderAttempts=2`）
- 未到着の補償
- H 決定 Lambda 応答に token / 共有秘密が出ないこと

SKIP:

- F SAM による削除 / 再デプロイ
- G 画面と API Gateway 経由の操作

## 7. Floci と実 AWS の差、環境制約

隠さず残す。

1. **PutRestockRequest の ResultPath**  
   Floci 2.7.0 では DynamoDB `putItem` の成功出力が `{}` だった。ASL の Task は ResultPath 省略時に入力全体を結果で置き換える。そのままだと次状態 `WaitForApproval` が `$.itemId` を解決できず `States.Runtime` で落ちた。`ResultPath: null` を足して入力を残す。実 AWS でも Task の既定 ResultPath は `$` なので、同じ ASL は実 AWS でも失敗しうる。実 AWS での再確認はまだしていない。

2. **この VM の Docker ネットワーク**  
   bridge では、ホストの `127.0.0.1:4566` には届く。同じネットワークの別コンテナから Floci のコンテナ IP へは届かなかった。Lambda 実行時は `Failed to get next invocation. No Response from endpoint` になった。`floci-up.sh` はこのとき host network に切り替える。切り替え後に Lambda / ESM / 業務シナリオが通った。一般的な Docker 環境で bridge のまま動くかは、この VM では未確認。

3. **Lambda は Docker が必要**  
   スタンドアロン `floci-aws` だけでは Lambda を実行できない。

4. **SAM / API Gateway / 画面**  
   Floci 検証は boto3 でリソースを直接作る。`sam deploy`、HTTP API の公開 URL、ブラウザ中継は対象外。

5. **時間短縮**  
   Floci 検証だけ承認 8 秒・配送 2 秒。実 AWS 手順の短縮可否は [aws-verify-v1.0.0.md](aws-verify-v1.0.0.md) に従う。

6. **Retry の細部**  
   一時失敗 1 回のあと `orderAttempts=2` で回復することは確認した。間隔・ジッタ・実行履歴の見え方が実 AWS と完全に同じかは未確認。

## 8. やっていないこと

- 本物の AWS への接続、認証、デプロイ、削除、課金操作
- Floci 通過を「実 AWS で動作確認済み」と扱うこと
- `./scripts/check.sh` に Docker / Floci を必須にすること

実 AWS の受け入れは、これまでどおり [aws-verify-v1.0.0.md](aws-verify-v1.0.0.md) と [recreate.md](recreate.md) をユーザーが実施する。
