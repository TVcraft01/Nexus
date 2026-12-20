#!/usr/bin/env bash
# Two real Nexus app processes on Linux, paired over the real iroh endpoint,
# running the real Llama 3.2 1B GGUF split: phone role = prefix (layers 0-7),
# PC role = suffix (layers 8-15 + head). Then the same PC process runs the full
# model alone for the baseline and compares token ids.
# Usage: tool/split_lab_real_e2e.sh [model.gguf] [evidence-dir]
# Nothing here prints a prompt, a tensor value or a key.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NEXUS_SPLIT_APP:-$ROOT/build/linux/x64/release/bundle/nexus}"
MODEL="${1:-${NEXUS_SPLIT_MODEL_PATH:-}}"
if [ -z "$MODEL" ]; then
  for candidate in \
    "$ROOT/../models/llama-3.2-1b-instruct-q4_k_m.gguf" \
    "$HOME/nexus-build/models/llama-3.2-1b-instruct-q4_k_m.gguf"; do
    [ -f "$candidate" ] && MODEL="$candidate" && break
  done
fi
if [ ! -f "$MODEL" ]; then
  echo "SPLIT_REAL error: model not found; pass model.gguf or set NEXUS_SPLIT_MODEL_PATH" >&2
  exit 2
fi
if [ ! -x "$APP" ]; then
  echo "SPLIT_REAL error: app not found at $APP (set NEXUS_SPLIT_APP)" >&2
  exit 2
fi
if [ ! -f "$(dirname "$APP")/libnexus_split.so" ] && [ -f "$ROOT/build/split_engine_linux/libnexus_split.so" ]; then
  cp "$ROOT/build/split_engine_linux/libnexus_split.so" "$(dirname "$APP")/libnexus_split.so"
fi
if [ ! -f "$(dirname "$APP")/lib/libnexus_split.so" ] && [ -f "$ROOT/build/split_engine_linux/libnexus_split.so" ]; then
  cp "$ROOT/build/split_engine_linux/libnexus_split.so" "$(dirname "$APP")/lib/libnexus_split.so"
fi
if [ ! -x "$(dirname "$APP")/nexus-core" ] && [ -x "$ROOT/build/nexus_core/nexus-core" ]; then
  cp "$ROOT/build/nexus_core/nexus-core" "$(dirname "$APP")/nexus-core"
fi

EVIDENCE_DIR="${2:-}"
if [ -n "$EVIDENCE_DIR" ]; then
  mkdir -p "$EVIDENCE_DIR"
  DIR="$(mktemp -d /tmp/nexus_split_real.XXXXXX)"
else
  DIR="$(mktemp -d /tmp/nexus_split_real.XXXXXX)"
fi
STAGE_PID=""
COORD_PID=""
cleanup() {
  [ -n "$COORD_PID" ] && kill "$COORD_PID" 2>/dev/null || true
  [ -n "$STAGE_PID" ] && kill "$STAGE_PID" 2>/dev/null || true
  if [ -z "$EVIDENCE_DIR" ]; then rm -rf "$DIR"; fi
}
trap cleanup EXIT

export NEXUS_SPLIT_LAB_DIR="$DIR"
export NEXUS_SPLIT_LAB_REAL=1
export NEXUS_SPLIT_MODEL_PATH="$MODEL"
export NEXUS_SPLIT_LAB_RUNS="${NEXUS_SPLIT_LAB_RUNS:-3}"
echo "SPLIT_REAL model=$MODEL runs=$NEXUS_SPLIT_LAB_RUNS labDir=$DIR"

NEXUS_SPLIT_LAB_ROLE=stage timeout 300 "$APP" >"$DIR/stage.log" 2>&1 &
STAGE_PID=$!
for _ in $(seq 1 600); do
  [ -f "$DIR/stage.ticket" ] && break
  if ! kill -0 "$STAGE_PID" 2>/dev/null; then
    echo "SPLIT_REAL error: stage exited early" >&2
    grep 'SPLIT_E2E' "$DIR/stage.log" >&2 || true
    tail -20 "$DIR/stage.log" >&2 || true
    exit 1
  fi
  sleep 0.1
done

NEXUS_SPLIT_LAB_ROLE=coord timeout 300 "$APP" >"$DIR/coord.log" 2>&1 &
COORD_PID=$!
set +e
wait "$COORD_PID"
COORD_CODE=$?
COORD_PID=""
wait "$STAGE_PID"
STAGE_CODE=$?
STAGE_PID=""
set -e

grep -E 'SPLIT_E2E|SPLIT_REAL' "$DIR/coord.log" || true
grep -E 'SPLIT_E2E|SPLIT_REAL' "$DIR/stage.log" || true
echo "SPLIT_REAL exit codes: coord=$COORD_CODE stage=$STAGE_CODE"
if [ -n "$EVIDENCE_DIR" ]; then
  cp "$DIR/coord.log" "$EVIDENCE_DIR/linux_real_coord.log"
  cp "$DIR/stage.log" "$EVIDENCE_DIR/linux_real_stage.log"
  [ -f "$DIR/result.json" ] && cp "$DIR/result.json" "$EVIDENCE_DIR/linux_real_result.json"
  rm -rf "$DIR"
fi
if [ -f "$DIR/result.json" ] && [ -z "$EVIDENCE_DIR" ]; then
  cat "$DIR/result.json"
  echo
fi
if [ "$COORD_CODE" -ne 0 ] || [ "$STAGE_CODE" -ne 0 ]; then
  echo "--- coord log tail ---" >&2
  tail -30 "$DIR/coord.log" >&2 || true
  echo "--- stage log tail ---" >&2
  tail -30 "$DIR/stage.log" >&2 || true
  exit 1
fi
echo "SPLIT_REAL PASS"
