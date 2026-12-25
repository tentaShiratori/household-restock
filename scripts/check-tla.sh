#!/usr/bin/env bash
# TLA+ / TLC による補充ワークフローのモデル検査。AWS には接続しない。
# どのカレントディレクトリから呼んでもリポジトリ根へ移動する。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TLA_VERSION="1.8.0"
TLA_JAR_URL="https://github.com/tlaplus/tlaplus/releases/download/v${TLA_VERSION}/tla2tools.jar"
TLA_SHA256_FILE="$ROOT/formal/tla/tla2tools.sha256"
CACHE_DIR="$ROOT/.cache/tla"
JAR_PATH="$CACHE_DIR/tla2tools.jar"
SPEC="$ROOT/formal/tla/Restock.tla"
MAIN_CFG="$ROOT/formal/tla/Restock.cfg"

if ! command -v mise >/dev/null 2>&1; then
  echo "ERROR: mise が PATH にありません。README の bootstrap を先に実行してください。" >&2
  exit 1
fi

mkdir -p "$CACHE_DIR"

echo "== Java (mise 固定) =="
mise exec -- java -version

need_download=1
if [[ -f "$JAR_PATH" ]]; then
  if (cd "$CACHE_DIR" && sha256sum -c "$TLA_SHA256_FILE" >/dev/null 2>&1); then
    need_download=0
  fi
fi

if [[ "$need_download" -eq 1 ]]; then
  echo "== tla2tools.jar ${TLA_VERSION} を取得 =="
  tmp_jar="$CACHE_DIR/tla2tools.jar.part"
  curl -fsSL "$TLA_JAR_URL" -o "$tmp_jar"
  mv "$tmp_jar" "$JAR_PATH"
  (cd "$CACHE_DIR" && sha256sum -c "$TLA_SHA256_FILE")
else
  echo "== tla2tools.jar ${TLA_VERSION} はキャッシュ済み（SHA-256 一致） =="
fi

run_tlc() {
  local cfg="$1"
  local metadir="$2"
  local logfile="$3"
  rm -rf "$metadir"
  mkdir -p "$metadir"
  set +e
  mise exec -- java -XX:+UseParallelGC -jar "$JAR_PATH" \
    -deadlock -workers 2 \
    -metadir "$metadir" \
    -config "$cfg" \
    "$SPEC" >"$logfile" 2>&1
  local code=$?
  set -e
  return "$code"
}

extract_stats() {
  local logfile="$1"
  grep -E "states generated|distinct states found|No error has been found|Invariant .* is violated|Temporal property .* was violated|Deadlock reached" "$logfile" || true
}

echo "== 本番モデル Restock.cfg =="
MAIN_LOG="$CACHE_DIR/tlc-main.log"
if ! run_tlc "$MAIN_CFG" "$CACHE_DIR/states-main" "$MAIN_LOG"; then
  echo "ERROR: 本番モデルが TLC で失敗しました。ログ: $MAIN_LOG" >&2
  extract_stats "$MAIN_LOG" >&2
  tail -n 40 "$MAIN_LOG" >&2
  exit 1
fi
extract_stats "$MAIN_LOG"
if ! grep -q "Model checking completed. No error has been found." "$MAIN_LOG"; then
  echo "ERROR: 本番モデルの成功メッセージがありません。ログ: $MAIN_LOG" >&2
  exit 1
fi

expect_violation() {
  local label="$1"
  local cfg="$2"
  local invariant="$3"
  local log="$CACHE_DIR/tlc-${label}.log"
  echo "== 壊れた変種 ${label}（${invariant} が落ちること） =="
  if run_tlc "$cfg" "$CACHE_DIR/states-${label}" "$log"; then
    echo "ERROR: 壊れた変種 ${label} が違反を出しませんでした。検査がバグを見逃しています。" >&2
    extract_stats "$log" >&2
    exit 1
  fi
  if ! grep -q "Invariant ${invariant} is violated." "$log"; then
    echo "ERROR: 壊れた変種 ${label} は失敗しましたが、期待した不変条件 ${invariant} ではありません。" >&2
    extract_stats "$log" >&2
    tail -n 40 "$log" >&2
    exit 1
  fi
  extract_stats "$log"
  echo "-- 反例のアクション列 (${label}) --"
  grep -E "^State [0-9]+:" "$log"
}

expect_violation "occupancy" "$ROOT/formal/tla/RestockBrokenOccupancy.cfg" "SingleOccupancy"
expect_violation "stock" "$ROOT/formal/tla/RestockBrokenStock.cfg" "StockAppliedAtMostOnce"
expect_violation "release" "$ROOT/formal/tla/RestockBrokenRelease.cfg" "TerminalLockReleased"

# TLC が仕様ディレクトリへ書くトレースは残さない
rm -f "$ROOT/formal/tla/"*_TTrace_*.tla "$ROOT/formal/tla/"*_TTrace_*.bin

echo "OK: TLA+ モデル検査完了（本番は違反 0、壊れた変種は期待どおり失敗。AWS 未接続）"
