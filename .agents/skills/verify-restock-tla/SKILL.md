---
name: verify-restock-tla
description: 補充ワークフローの TLA+ モデルを実コードと同期し、TLC で再検証する。ASL・占有・承認・加算・補償を変えたとき、または ./scripts/check-tla.sh が落ちたときに使う。
---

# verify-restock-tla

**次にやること:** 下の対象ファイルを開き、モデルとのずれを直してから `./scripts/check-tla.sh` を実行する。

このスキルはプロジェクトローカルである。上流の `i-have-adhd` / `yomiyasu` は改造しない。AWS には接続しない。

## 1. 対象ファイル

実装側（正）:

- `statemachine/restock.asl.json`
- `src/household_restock/keys.py`
- `src/household_restock/occupancy.py`
- `src/household_restock/handler.py`
- `src/household_restock/evaluate.py`
- `src/household_restock/approval.py`
- `src/household_restock/store_token.py`
- `src/household_restock/decision_api.py`
- `src/household_restock/order.py`
- `src/household_restock/order_lambda.py`
- `src/household_restock/stock_apply.py`
- `src/household_restock/compensation.py`
- `src/household_restock/asl_guards.py`

モデル側:

- `formal/tla/Restock.tla`
- `formal/tla/Restock.cfg`
- `formal/tla/RestockBrokenOccupancy.cfg`
- `formal/tla/RestockBrokenStock.cfg`
- `formal/tla/RestockBrokenRelease.cfg`
- `docs/plan/tla-verification.md` の対応表

## 2. 同期済みとみなす基準

次がすべて成り立つとき、モデルは実装と同期している。

1. ASL の補償順が `CancelOrder` → `CancelRestockRequest` → `ReleaseLock` のまま
2. LOCK の Put 条件が `attribute_not_exists(sk) OR streamEventId = :eid` のまま
3. ApplyStock の claim 条件が `attribute_not_exists(stockApplied) AND #s = :arrived` のまま
4. `Restock.tla` のアクション名が、対応表の ASL / 関数と食い違っていない
5. 本番 cfg の `Bug*` がすべて `FALSE`
6. `./scripts/check-tla.sh` が成功する

条件式・ステート名・補償順のどれかを変えたら、基準 1〜4 を更新してから検査する。

## 3. 実行コマンド

```bash
mise install
./scripts/check-tla.sh
```

期待末尾: `OK: TLA+ モデル検査完了（本番は違反 0、壊れた変種は期待どおり失敗。AWS 未接続）`

品質ゲート全体は `./scripts/check.sh`。TLC だけ切り出すときは `check-tla.sh` を使う。

## 4. 反例と状態図の読み方

1. 本番が落ちたら、TLC ログの `Invariant ... is violated` または活性違反を読む
2. `State N: <ActionName(...)>` の列を、対応表の実コードへ戻す
3. 壊れた変種が落ちない場合は、モデルか不変条件がバグを隠している
4. 状態遷移を図で追うときは、pstack の `/statechart` スキルを名前で呼び、そのスキルの手順に従う。コマンドやインストールパスはここに書かない

反例はモデル上の経路である。AWS の実行履歴そのものではない。

## 5. やってはいけないこと

- AWS への接続、デプロイ、削除
- 本番 cfg で `Bug*` を TRUE にしたまま検査を通すこと
- 上流スキル本体の改造
- モデル検査の成功を「AWS で動いた」と書くこと
