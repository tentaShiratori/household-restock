#!/usr/bin/env bash
# Floci を停止し、このリポジトリが作ったローカル状態を片付ける。
# 本物の AWS リソースは対象にしない。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/floci-common.sh
source "${ROOT}/scripts/floci-common.sh"

export_floci_aws_env

echo "== Floci を停止 =="

if docker_available; then
  if compose_available && [[ -f "${ROOT}/compose.yaml" ]]; then
    docker compose -f "${ROOT}/compose.yaml" down --remove-orphans >/dev/null 2>&1 || true
  fi
  docker rm -f "$FLOCI_CONTAINER_NAME" >/dev/null 2>&1 || true
  # Floci が起動した Lambda コンテナが残っていれば名前接頭辞で止める
  leftover="$(docker ps -aq --filter "name=floci" || true)"
  if [[ -n "$leftover" ]]; then
    # shellcheck disable=SC2086
    docker rm -f $leftover >/dev/null 2>&1 || true
  fi
fi

if [[ -f "$FLOCI_PID_FILE" ]]; then
  pid="$(cat "$FLOCI_PID_FILE")"
  if kill -0 "$pid" >/dev/null 2>&1; then
    kill "$pid" >/dev/null 2>&1 || true
    sleep 1
    kill -9 "$pid" >/dev/null 2>&1 || true
  fi
  rm -f "$FLOCI_PID_FILE"
fi

# ポートを掴んだままの floci-aws がいれば止める
if command -v fuser >/dev/null 2>&1; then
  fuser -k "${FLOCI_PORT}/tcp" >/dev/null 2>&1 || true
fi

rm -rf "${FLOCI_STATE_DIR}/data"
rm -f "$FLOCI_NETWORK_MODE_FILE" "$FLOCI_LAMBDA_ENDPOINT_FILE"
echo "OK: Floci を停止しました（AWS 本番は未操作）"
