# TLA+ モデル（補充ワークフロー）

**次にやること:** リポジトリ根で `./scripts/check-tla.sh` を実行する。

期待末尾: `OK: TLA+ モデル検査完了（本番は違反 0、壊れた変種は期待どおり失敗。AWS 未接続）`

このディレクトリは、Step Functions と DynamoDB 単一テーブルによる日用品自動補充を、TLC で全状態探索するための有界モデルを置く。AWS には接続しない。設計判断と対応表の本文は [docs/plan/tla-verification.md](../../docs/plan/tla-verification.md) にある。

## 1. ファイル

| ファイル | 役割 |
| --- | --- |
| `Restock.tla` | 本番モデル。変数・アクションと実コードの対応をコメントで書く |
| `Restock.cfg` | 本番の定数・不変条件・活性・デッドロック検査 |
| `RestockBrokenOccupancy.cfg` | 占有の条件付き書き込みを外した変種 |
| `RestockBrokenStock.cfg` | `stockApplied` ガードを外した変種 |
| `RestockBrokenRelease.cfg` | 補償後の LOCK 解放を外した変種 |
| `tla2tools.sha256` | TLA+ Tools 1.8.0 の `tla2tools.jar` の SHA-256 |

壊れた変種は、検査がバグを見逃さないことを確かめるために使う。本番の `Restock.cfg` では `Bug*` 定数をすべて `FALSE` にする。

## 2. 実行

1. `mise install` で Java（Temurin 21.0.13.1+2.0.LTS）を入れる
2. `./scripts/check-tla.sh` を実行する
3. 本番モデルが違反 0 で終わることを確認する
4. 続く 3 つの変種が、それぞれ期待した不変条件で落ちることを確認する

初回は `tla2tools.jar` を GitHub Releases から取得し、SHA-256 が一致したときだけ使う。jar は `.cache/tla/` に置き、Git には入れない。

単体で TLC を動かす例:

```bash
mise exec -- java -jar .cache/tla/tla2tools.jar \
  -deadlock -config formal/tla/Restock.cfg formal/tla/Restock.tla
```

## 3. 検証する性質

| 名前 | 種類 | 守る内容 |
| --- | --- | --- |
| `SingleOccupancy` | 不変条件 | 同じ品目で LOCK を同時に 2 つ以上持たない |
| `StockAppliedAtMostOnce` | 不変条件 | 1 補充につき在庫加算は最大 1 回 |
| `CompensationIdempotent` | 不変条件 | 注文取消・補充取消はそれぞれ最大 1 回 |
| `CompensationOrder` | 不変条件 | `CANCELLED` なら注文取消済み |
| `TerminalLockReleased` | 不変条件 | `Done` / `Skipped` の実行は LOCK を残さない |
| `EventuallySettled` | 活性 | 開始した補充は `Done` か `Skipped` に到達する |
| デッドロック検査 | TLC | 終端の自己ループ以外で行き詰まらない |

## 4. このモデルが見ないもの

- AWS 実環境の IAM、ネットワーク、サービスの待ち時間
- 複数品目、複数テーブル
- 承認 API の共有秘密や task token の秘匿
- 画面と e2e

これらは単体テスト、`./scripts/check.sh`、ユーザー自身の AWS 検証で扱う。モデル検査の成功は、AWS 上で動いたことの代わりにはならない。
