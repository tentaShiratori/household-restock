#!/usr/bin/env bash
# Floci を loopback:4566 で起動する。本物の AWS には接続しない。
# Docker があれば公式イメージ floci/floci:2.7.0、なければスタンドアロン floci-aws。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/floci-common.sh
source "${ROOT}/scripts/floci-common.sh"

export_floci_aws_env

mkdir -p "$FLOCI_STATE_DIR"

start_with_compose() {
  echo "== Docker Compose で Floci ${FLOCI_VERSION} を起動 =="
  docker compose -f "${ROOT}/compose.yaml" up -d
  write_network_mode "bridge" "http://floci:4566"
}

start_with_docker_bridge() {
  echo "== Docker で Floci ${FLOCI_VERSION} を起動（bridge） =="
  docker rm -f "$FLOCI_CONTAINER_NAME" >/dev/null 2>&1 || true
  docker network create "$(compose_network_name)" >/dev/null 2>&1 || true
  docker run -d --name "$FLOCI_CONTAINER_NAME" \
    --network "$(compose_network_name)" \
    --network-alias floci \
    -p "127.0.0.1:${FLOCI_PORT}:4566" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -u root \
    -e FLOCI_DEFAULT_REGION=ap-northeast-1 \
    -e FLOCI_STORAGE_MODE=memory \
    -e FLOCI_SERVICES_UI_ENABLED=false \
    -e FLOCI_HOSTNAME=floci \
    -e FLOCI_DOCKER_HOST_OVERRIDE=floci \
    -e FLOCI_SERVICES_LAMBDA_DOCKER_NETWORK="$(compose_network_name)" \
    -e FLOCI_SERVICES_LAMBDA_INIT_TIMEOUT_SECONDS=60 \
    "$FLOCI_IMAGE"
  write_network_mode "bridge" "http://floci:4566"
}

start_with_docker_host() {
  echo "== Docker で Floci ${FLOCI_VERSION} を起動（host network） =="
  echo "理由: コンテナ間通信が届かないため、Lambda が Runtime API に届く host 網を使います。"
  if compose_available; then
    docker compose -f "${ROOT}/compose.yaml" down --remove-orphans >/dev/null 2>&1 || true
  fi
  docker rm -f "$FLOCI_CONTAINER_NAME" >/dev/null 2>&1 || true
  leftover="$(docker ps -aq --filter "name=floci-aws-" || true)"
  if [[ -n "$leftover" ]]; then
    # shellcheck disable=SC2086
    docker rm -f $leftover >/dev/null 2>&1 || true
  fi
  docker run -d --name "$FLOCI_CONTAINER_NAME" \
    --network host \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -u root \
    -e FLOCI_DEFAULT_REGION=ap-northeast-1 \
    -e FLOCI_STORAGE_MODE=memory \
    -e FLOCI_SERVICES_UI_ENABLED=false \
    -e FLOCI_SERVICES_LAMBDA_DOCKER_NETWORK=host \
    -e FLOCI_SERVICES_LAMBDA_INIT_TIMEOUT_SECONDS=60 \
    "$FLOCI_IMAGE"
  write_network_mode "host" "http://127.0.0.1:${FLOCI_PORT}"
}

start_with_docker() {
  local mode="${FLOCI_NETWORK_MODE:-auto}"
  if [[ "$mode" == "host" ]]; then
    start_with_docker_host
    return 0
  fi
  if [[ "$mode" == "bridge" ]]; then
    if compose_available; then
      start_with_compose
    else
      start_with_docker_bridge
    fi
    return 0
  fi
  if compose_available; then
    start_with_compose
  else
    start_with_docker_bridge
  fi
  wait_for_floci
  if icc_probe_ok; then
    echo "OK: コンテナ間から Floci に届きます（bridge）"
    return 0
  fi
  echo "注意: 同じ Docker ネットワーク上のコンテナから Floci に届きません。"
  start_with_docker_host
}

download_native_binary() {
  local asset expected dest tmp
  asset="$(native_asset_name)"
  expected="$(native_expected_sha256 "$asset")"
  dest="${FLOCI_BIN_DIR}/floci-aws"
  mkdir -p "$FLOCI_BIN_DIR"
  if [[ -x "$dest" ]]; then
    local actual
    actual="$(sha256sum "$dest" | awk '{print $1}')"
    if [[ "$actual" == "$expected" ]]; then
      return 0
    fi
    echo "既存バイナリのハッシュが一致しないため取り直します。"
    rm -f "$dest"
  fi
  tmp="${dest}.download"
  echo "== スタンドアロン ${asset} (${FLOCI_VERSION}) を取得 =="
  curl -fsSL -o "$tmp" \
    "https://github.com/floci-io/floci/releases/download/${FLOCI_VERSION}/${asset}"
  local actual
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    rm -f "$tmp"
    echo "ERROR: ${asset} の sha256 が一致しません。" >&2
    echo "       expected=${expected}" >&2
    echo "       actual=${actual}" >&2
    exit 1
  fi
  mv "$tmp" "$dest"
  chmod 755 "$dest"
}

start_with_native() {
  echo "== スタンドアロン floci-aws ${FLOCI_VERSION} を起動 =="
  echo "注意: Docker が無い場合、Lambda は動きません（DynamoDB / Step Functions は可）。"
  download_native_binary
  if [[ -f "$FLOCI_PID_FILE" ]]; then
    local old_pid
    old_pid="$(cat "$FLOCI_PID_FILE")"
    if kill -0 "$old_pid" >/dev/null 2>&1; then
      echo "既存プロセス pid=${old_pid} を待ちます。"
      wait_for_floci
      write_network_mode "native" "http://127.0.0.1:${FLOCI_PORT}"
      return 0
    fi
    rm -f "$FLOCI_PID_FILE"
  fi
  FLOCI_PORT="$FLOCI_PORT" \
    FLOCI_DEFAULT_REGION=ap-northeast-1 \
    FLOCI_STORAGE_MODE=memory \
    FLOCI_SERVICES_UI_ENABLED=false \
    "${FLOCI_BIN_DIR}/floci-aws" >"$FLOCI_LOG_FILE" 2>&1 &
  echo $! >"$FLOCI_PID_FILE"
  write_network_mode "native" "http://127.0.0.1:${FLOCI_PORT}"
}

if floci_health_ok; then
  if docker_available && docker inspect "$FLOCI_CONTAINER_NAME" >/dev/null 2>&1; then
    current_net="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$FLOCI_CONTAINER_NAME")"
    if [[ "$current_net" != "host" ]] && ! icc_probe_ok; then
      echo "注意: 起動中の Floci に、同じネットワークのコンテナから届きません。"
      start_with_docker_host
      wait_for_floci
      echo "OK: Floci ${FLOCI_VERSION} 起動 (${AWS_ENDPOINT_URL}, host network)"
      echo "    ダミー認証: AWS_ACCESS_KEY_ID=test / AWS_DEFAULT_REGION=ap-northeast-1"
      echo "    本物の AWS には接続していません。"
      exit 0
    fi
    if [[ "$current_net" == "host" ]]; then
      write_network_mode "host" "http://127.0.0.1:${FLOCI_PORT}"
    else
      write_network_mode "bridge" "http://floci:4566"
    fi
  elif [[ -f "$FLOCI_PID_FILE" ]]; then
    write_network_mode "native" "http://127.0.0.1:${FLOCI_PORT}"
  fi
  echo "OK: Floci はすでに起動しています (${AWS_ENDPOINT_URL}, version ${FLOCI_VERSION})"
  exit 0
fi

if docker_available; then
  start_with_docker
else
  start_with_native
fi

wait_for_floci
echo "OK: Floci ${FLOCI_VERSION} 起動 (${AWS_ENDPOINT_URL})"
echo "    ダミー認証: AWS_ACCESS_KEY_ID=test / AWS_DEFAULT_REGION=ap-northeast-1"
echo "    本物の AWS には接続していません。"
