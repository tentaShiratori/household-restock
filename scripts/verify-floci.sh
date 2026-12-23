#!/usr/bin/env bash
# Floci 上で DynamoDB / Streams / Lambda / Step Functions の業務シナリオを検証する。
# ./scripts/check.sh とは独立。Docker / Floci が無くても品質ゲートは通る。
# 本物の AWS には接続しない。通過しても「実 AWS で動作確認済み」ではない。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/floci-common.sh
source "${ROOT}/scripts/floci-common.sh"

if ! command -v mise >/dev/null 2>&1; then
  echo "ERROR: mise が PATH にありません。README の導入を先に実行してください。" >&2
  exit 1
fi

export_floci_aws_env

echo "== Floci 起動確認 =="
"${ROOT}/scripts/floci-up.sh"
require_loopback_aws_endpoint
load_lambda_endpoint
if [[ -n "${FLOCI_LAMBDA_AWS_ENDPOINT_URL:-}" ]]; then
  echo "Lambda から見た Floci: ${FLOCI_LAMBDA_AWS_ENDPOINT_URL}"
fi

echo "== 安全ガード（Python） =="
mise exec -- uv run household-restock-floci-guard

echo "== Floci 業務検証 =="
mise exec -- uv sync --locked --check
mise exec -- uv run household-restock-floci-verify
