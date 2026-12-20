#!/usr/bin/env bash
# Two real Nexus app processes on Linux, paired over the real iroh endpoint,
# running the deterministic reference model split across the process boundary.
# The stage writes its ticket; the coordinator pairs with it in the temporary
# lab directory, runs the split, compares with the one-device result and writes
# the numeric-only result file. Nothing here prints a prompt, a tensor or a key.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NEXUS_SPLIT_APP:-$ROOT/build/linux/x64/release/bundle/nexus}"
if [ ! -x "$APP" ]; then
  echo "SPLIT_E2E error: app not found at $APP (set NEXUS_SPLIT_APP)" >&2
  exit 2
fi
if [ ! -f "$(dirname "$APP")/libirohdart_ffi.so" ] && [ -n "${NEXUS_IROH_LIB:-}" ]; then
  cp "$NEXUS_IROH_LIB" "$(dirname "$APP")/libirohdart_ffi.so"
fi
if [ ! -x "$(dirname "$APP")/nexus-core" ] && [ -x "$ROOT/build/nexus_core/nexus-core" ]; then
  cp "$ROOT/build/nexus_core/nexus-core" "$(dirname "$APP")/nexus-core"
fi

DIR="$(mktemp -d /tmp/nexus_split_e2e.XXXXXX)"
STAGE_PID=""
COORD_PID=""
cleanup() {
  [ -n "$COORD_PID" ] && kill "$COORD_PID" 2>/dev/null || true
  [ -n "$STAGE_PID" ] && kill "$STAGE_PID" 2>/dev/null || true
  rm -rf "$DIR"
}
trap cleanup EXIT

export NEXUS_SPLIT_LAB_DIR="$DIR"
echo "SPLIT_E2E lab dir: $DIR"

NEXUS_SPLIT_LAB_ROLE=stage timeout 120 "$APP" >"$DIR/stage.log" 2>&1 &
STAGE_PID=$!

# Wait until the stage has published its ticket before starting the coordinator.
for _ in $(seq 1 200); do
  [ -f "$DIR/stage.ticket" ] && break
  if ! kill -0 "$STAGE_PID" 2>/dev/null; then
    echo "SPLIT_E2E error: stage exited early" >&2
    grep 'SPLIT_E2E' "$DIR/stage.log" >&2 || true
    exit 1
  fi
  sleep 0.1
done

NEXUS_SPLIT_LAB_ROLE=coord timeout 120 "$APP" >"$DIR/coord.log" 2>&1 &
COORD_PID=$!

set +e
wait "$COORD_PID"
COORD_CODE=$?
COORD_PID=""
wait "$STAGE_PID"
STAGE_CODE=$?
STAGE_PID=""
set -e

grep 'SPLIT_E2E' "$DIR/coord.log" || true
grep 'SPLIT_E2E' "$DIR/stage.log" || true
echo "SPLIT_E2E exit codes: coord=$COORD_CODE stage=$STAGE_CODE"
if [ -f "$DIR/result.json" ]; then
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
echo "SPLIT_E2E PASS"
