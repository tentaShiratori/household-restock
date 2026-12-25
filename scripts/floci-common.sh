#!/usr/bin/env bash
# Floci 起動・停止・検証で共有する定数と関数。
# source 専用。AWS 本番へは接続しない。

# shellcheck source=scripts/floci-guard.sh
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/scripts/floci-guard.sh"

FLOCI_VERSION="2.7.0"
FLOCI_IMAGE="floci/floci:${FLOCI_VERSION}"
FLOCI_CONTAINER_NAME="household-restock-floci"
FLOCI_PORT="4566"
FLOCI_DEFAULT_ENDPOINT="http://127.0.0.1:${FLOCI_PORT}"
FLOCI_STATE_DIR="${ROOT}/.floci"
FLOCI_BIN_DIR="${FLOCI_STATE_DIR}/bin"
FLOCI_PID_FILE="${FLOCI_STATE_DIR}/floci-aws.pid"
FLOCI_LOG_FILE="${FLOCI_STATE_DIR}/floci-aws.log"
FLOCI_NETWORK_MODE_FILE="${FLOCI_STATE_DIR}/network-mode"
FLOCI_PROBE_IMAGE="curlimages/curl:8.11.1"
FLOCI_LAMBDA_ENDPOINT_FILE="${FLOCI_STATE_DIR}/lambda-endpoint"

# 公式 GitHub Release 2.7.0 の sha256（sha256sums.txt）
FLOCI_SHA256_LINUX_AMD64="ce417f693d03c28efb4f12048c3e60d48c14816d413e36a245c6e44624d8ecc1"
FLOCI_SHA256_LINUX_ARM64="379c7f9f40c31bb267af87478d85caff659ae1fa77fd1523e83763bbbe5a97fa"

export_floci_aws_env() {
  export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-test}"
  export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-test}"
  export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-ap-northeast-1}"
  export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-$FLOCI_DEFAULT_ENDPOINT}"
  export AWS_EC2_METADATA_DISABLED=true
  require_loopback_aws_endpoint
}

docker_available() {
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

compose_available() {
  docker_available && docker compose version >/dev/null 2>&1
}

floci_health_ok() {
  local body
  body="$(curl -fsS -m 3 "${AWS_ENDPOINT_URL}/_floci/health" 2>/dev/null || true)"
  [[ "$body" == *'"status":"UP"'* ]]
}

wait_for_floci() {
  local i
  for i in $(seq 1 60); do
    if floci_health_ok; then
      return 0
    fi
    sleep 1
  done
  echo "ERROR: Floci が ${AWS_ENDPOINT_URL} で応答しません。" >&2
  return 1
}

native_asset_name() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64 | amd64) echo "floci-aws-linux-amd64" ;;
    aarch64 | arm64) echo "floci-aws-linux-arm64" ;;
    *)
      echo "ERROR: 未対応アーキテクチャです: ${arch}" >&2
      return 1
      ;;
  esac
}

write_network_mode() {
  local mode="$1"
  local lambda_endpoint="$2"
  mkdir -p "$FLOCI_STATE_DIR"
  printf '%s\n' "$mode" >"$FLOCI_NETWORK_MODE_FILE"
  printf '%s\n' "$lambda_endpoint" >"$FLOCI_LAMBDA_ENDPOINT_FILE"
}

load_lambda_endpoint() {
  if [[ -f "$FLOCI_LAMBDA_ENDPOINT_FILE" ]]; then
    FLOCI_LAMBDA_AWS_ENDPOINT_URL="$(tr -d '\n' <"$FLOCI_LAMBDA_ENDPOINT_FILE")"
    export FLOCI_LAMBDA_AWS_ENDPOINT_URL
  fi
}

compose_network_name() {
  echo "household-restock_default"
}

floci_container_ip() {
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
    "$FLOCI_CONTAINER_NAME" 2>/dev/null || true
}

# 同じ Docker ネットワーク上の別コンテナから Floci:4566 へ届くか。
# ホストの 127.0.0.1:4566 が通っても、Lambda コンテナから届かない環境がある。
icc_probe_ok() {
  local net ip
  net="$(compose_network_name)"
  ip="$(floci_container_ip)"
  if [[ -z "$ip" ]]; then
    return 1
  fi
  docker pull "$FLOCI_PROBE_IMAGE" >/dev/null
  docker run --rm --network "$net" "$FLOCI_PROBE_IMAGE" \
    -fsS -m 3 "http://${ip}:4566/_floci/health" >/dev/null 2>&1
}

native_expected_sha256() {
  local asset="$1"
  case "$asset" in
    floci-aws-linux-amd64) echo "$FLOCI_SHA256_LINUX_AMD64" ;;
    floci-aws-linux-arm64) echo "$FLOCI_SHA256_LINUX_ARM64" ;;
    *)
      echo "ERROR: 未知の資産名です: ${asset}" >&2
      return 1
      ;;
  esac
}
