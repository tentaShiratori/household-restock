# household-restock

**次にやること:** 下の「1. 導入」→ `./scripts/check.sh` →（任意）`./scripts/verify-floci.sh` →（任意）`mise exec -- uv run python scripts/serve-ui.py` → 自分の AWS で [再作成](docs/recreate.md) と [v1.0.0 検証](docs/aws-verify-v1.0.0.md)。

Lambda・Step Functions・DynamoDB を学ぶ日用品自動補充の練習用リポジトリ。  

**いまあるもの:** [完成までの計画](docs/plan/README.md)、品質ツール、**v0.1.0〜v1.0.0**（判定・占有・承認・画面・注文/Wait・冪等加算・補償・受け入れ表・選定理由・`template.yaml`）、TLA+ による補充のモデル検査（`formal/tla/`）。  
**ないもの:** AWS デプロイ済み環境（**エージェントは AWS に接続しない**）。A〜H は **実装済み・AWS 検証待ち**。Floci でのローカル検証は [docs/floci-verify.md](docs/floci-verify.md)。Floci 通過は実 AWS 確認済みを意味しない。

## ツールの役割（二重管理しない）

| 層 | 固定の場所 | 中身 |
| --- | --- | --- |
| ランタイム / CLI | `mise.toml` + `mise.lock` | Python **3.12.16**、Node **22.23.4**、`npm:skills` **1.7.6**、**uv 0.13.7**、Java **Temurin 21.0.13.1+2.0.LTS** |
| Python パッケージ | `pyproject.toml` + `uv.lock` | pytest / pytest-cov / Ruff / **ty** / vulture / **aws-sam-cli**、`src/household_restock` |
| IaC（v1.0.0） | `template.yaml` + `statemachine/` | Streams・占有・承認・注文・Wait・冪等加算・補償（SAM 管理） |
| ローカル AWS 代替 | `compose.yaml` + `scripts/floci-*.sh` | Floci **2.7.0**（loopback:4566。本物の AWS には繋がない） |
| 最小 UI | `web/` + `scripts/serve-ui.py` | localhost 中継（秘密はブラウザに出さない） |
| e2e（npm） | `package.json` + `package-lock.json` | **e2e 0.23.0** + `@e2e-dev/web` 0.15.5（mise の npm ツールには載せない） |
| 文書スキル | `.agents/skills/` + `skills-lock.json` | `i-have-adhd` / `yomiyasu`（手順は [AGENTS.md](AGENTS.md)） |
| TLA+ / TLC | `formal/tla/` + `scripts/check-tla.sh` | TLA+ Tools **1.8.0**（jar は SHA-256 固定で取得。Git には入れない） |

- **mise**: ツール版の固定と `mise exec`
- **uv**: Python 依存の解決・ロック・仮想環境・`uv run`
- **npm**: e2e だけ。`npm:skills` は mise 側のまま。同じ npm パッケージを二重管理しない
- AWS CLI: 任意。ローカル検証では不要。**deploy / 接続はユーザーが自分で行う**（エージェントはしない）
- Docker: `sam build` のデフォルト（コンテナなし）で可。`--use-container` は任意。Floci の Lambda 実行には Docker が必要

検証済みの mise 本体: **2026.10.11**（linux-x64）。導入手順は次節。

## 1. 導入

```bash
git clone https://github.com/tentaShiratori/household-restock.git
cd household-restock
```

### 1-1. mise を入れる（本体も 2026.10.11 固定）

```bash
curl -fsSL https://mise.run | MISE_VERSION=v2026.10.11 sh
export PATH="$HOME/.local/bin:$PATH"
mise --version   # 期待: 2026.10.11 …
```

チェックサムが取れない・一致しない場合はインストールしない。

### 1-2. プロジェクトのツールを入れる

```bash
mise trust          # 初回のみ
mise install        # Python / Node / skills / uv
mise ls --current
mise exec -- python --version   # 期待: Python 3.12.16
mise exec -- node --version     # 期待: v22.23.4
mise exec -- skills --version   # 期待: 1.7.6
mise exec -- uv --version       # 期待: uv 0.13.7 …
mise exec -- java -version      # 期待: 21.0.13.1 …
```

### 1-3. Python 依存を同期する（uv）

```bash
mise exec -- uv sync --locked
mise exec -- uv lock --check
mise exec -- uv pip check       # 期待: All installed packages are compatible
```

### 1-4. e2e 依存を同期する（npm・mise 固定 Node）

```bash
mise exec -- npm ci
mise exec -- npm run e2e:version   # 期待: 0.23.0
```

`mise exec --` で mise 固定の Node / npm を使う（PATH 上の別 Node に依存しない）。  
テレメトリは標準で切る（`E2E_TELEMETRY_DISABLED=1` / `DO_NOT_TRACK=1`。npm scripts にも付与済み）。  
AI モデルや API キーは**要求しない**（engine/gateway とも none）。秘密情報を記録しない。

### 1-5. 文書スキル（既に repo に同梱）

```bash
mise exec -- skills list
# 期待: i-have-adhd と yomiyasu が ./.agents/skills/ に出る
```

## 2. 検証（単一コマンド）

```bash
./scripts/check.sh
# 期待末尾: OK: 品質チェック完了（AWS 未接続・業務機能未検証・e2e シナリオは未作成）
```

中身の対応:

| チェック | コマンド（check.sh 内） | 期待 |
| --- | --- | --- |
| unit + coverage | `mise exec -- uv run pytest` | 判定・Streams 解釈など **80% 以上**（handler 入口は omit） |
| lint | `ruff check .` | 問題なし |
| format | `ruff format --check .` | 問題なし |
| deadcode | `vulture src tests` | 未使用なし |
| typecheck | `ty check`（Astral **ty 0.0.99**、Beta / 1.0 前） | 問題なし（警告も失敗） |
| e2e tooling | `mise exec -- npm run e2e:version` / `e2e:doctor` | `0.23.0`、doctor 成功 |
| TLA+ / TLC | `./scripts/check-tla.sh`（`check.sh` 内でも実行） | 本番モデルは違反 0。壊れた変種は期待どおり失敗 |

環境だけ再確認するときは `./scripts/check-env.sh`（SAM と skills の有無も含む軽い確認）。

### coverage について

測定対象は `src/household_restock` の純ロジック（handler は omit）。  
**coverage≥80 はローカル品質ゲートであり、AWS 上の受け入れ完了を意味しない。**

### typecheck（ty）について

- Astral の [`ty`](https://docs.astral.sh/ty/) **0.0.99**（PyPI Development Status: Beta。1.0 前のプレビュー相当）
- uv の dev 依存で固定（mise では管理しない）
- 対象: `src` と `tests`。Python 3.12。`rules.all = "error"`、`error-on-warning = true`、厳格な narrowing

### e2e について

- パッケージはユーザー指定の npm [`e2e`](https://www.npmjs.com/package/e2e) **0.23.0**（tester-army、Apache-2.0）
- 設定は `e2e.config.ts`（`init --engine none --gateway none` 相当）。画面やテスト用アプリは作っていない
- シナリオは [v0.3.0](docs/plan/v0.3.0.md) 以降の最小画面向け（`tests/ui.e2e.ts`）。`./scripts/check.sh` 内で実行する
- GitHub Actions の CI 追加は今回の範囲外（必要なら別途提案）

### Floci（ローカル。本物の AWS には繋がない）

```bash
./scripts/floci-up.sh
./scripts/verify-floci.sh
./scripts/floci-down.sh
```

詳細と、Floci で見られる範囲 / 実 AWS が必要な範囲は [docs/floci-verify.md](docs/floci-verify.md)。  
`./scripts/check.sh` は Docker / Floci なしで通る。

### TLA+（ローカルのモデル検査）

```bash
./scripts/check-tla.sh
# 期待末尾: OK: TLA+ モデル検査完了（本番は違反 0、壊れた変種は期待どおり失敗。AWS 未接続）
```

設計と対応表: [docs/plan/tla-verification.md](docs/plan/tla-verification.md)、[formal/tla/README.md](formal/tla/README.md)。  
AWS 実環境の実行履歴は、この検査の対象外。


### SAM（ローカル）

```bash
SAM_CLI_TELEMETRY=0 mise exec -- uv run sam validate --lint
SAM_CLI_TELEMETRY=0 mise exec -- uv run sam build
```

### 在庫更新と承認（ユーザーの AWS）

```bash
./scripts/update-stock.sh <TableName> toilet-paper 2 3
APPROVAL_SHARED_SECRET='…' \
  ./scripts/decide-restock.sh "<ApprovalApiUrl>" toilet-paper "<streamEventId>" approve
```

- 全体: [docs/aws-verify-v1.0.0.md](docs/aws-verify-v1.0.0.md) / [docs/recreate.md](docs/recreate.md)
- 受け入れ表: [docs/plan/v1.0.0-acceptance.md](docs/plan/v1.0.0-acceptance.md)
- 選定理由: [docs/plan/why-step-functions.md](docs/plan/why-step-functions.md)
- deploy 時の `ApprovalSharedSecret` は NoEcho。リポジトリに書かない

### やっていないこと / 未検証

- AWS 認証・デプロイ・課金操作（エージェントは実施しない）
- 受け入れ A〜H の **AWS 上の業務確認は未検証**（実装済み・AWS 検証待ち）。Floci で通した項目があっても、この状態は変わらない
- Floci 対象外: 受け入れ F（SAM 再作成）と G（画面の AWS 中継）
- 発展要件（Map / JSONata / Express / durable 比較 / アラーム）は対象外

## 3. 関連リンク

- [docs/plan/README.md](docs/plan/README.md) … 全体ロードマップと要件追跡
- [docs/plan/v1.0.0.md](docs/plan/v1.0.0.md) … 完成受け入れ
- [docs/recreate.md](docs/recreate.md) … 削除・再デプロイと画面中継の再現
- [docs/floci-verify.md](docs/floci-verify.md) … Floci でのローカル検証（実 AWS の代替ではない）
- [AGENTS.md](AGENTS.md) … 文書スキルと品質コマンド
- [docs/plan/tla-verification.md](docs/plan/tla-verification.md) … TLA+ モデルの対応表と境界
- [docs/skills-sources.md](docs/skills-sources.md) … skill のソース commit / ライセンス

秘密情報・`.venv`・`node_modules`・`.aws-sam`・ビルド成果物は `.gitignore` で除外。
