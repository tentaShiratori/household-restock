#!/usr/bin/env bash
# Floci 向け共通ガード。本物の AWS エンドポイントなら即座に終了する。
# 他の Floci スクリプトから source する。単体でも実行できる。
set -euo pipefail

require_loopback_aws_endpoint() {
  local url="${AWS_ENDPOINT_URL:-}"
  if [[ -z "$url" ]]; then
    echo "ERROR: AWS_ENDPOINT_URL が未設定です。Floci 向けは http://127.0.0.1:4566 を使います。" >&2
    exit 1
  fi
  if [[ "$url" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]{1,5})?/?$ ]]; then
    return 0
  fi
  echo "ERROR: AWS_ENDPOINT_URL は http://localhost:... または http://127.0.0.1:... だけを許可します。" >&2
  echo "       受け取った値: ${url}" >&2
  echo "       本物の AWS へは接続しません。" >&2
  exit 1
}

# 直接実行されたときだけ検査する（source 時は呼び出し側が使う）。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_loopback_aws_endpoint
  echo "OK: AWS_ENDPOINT_URL は loopback です (${AWS_ENDPOINT_URL})"
fi
