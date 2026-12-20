#!/usr/bin/env bash
# Builds the Rust PC split engine and puts the binary in build/nexus_core/.
# Usage: tool/build_nexus_core.sh
# Needs the Rust toolchain (cargo); no secrets or model files are used here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/nexus_core"
CARGO="${CARGO:-}"

if [ -z "$CARGO" ]; then
  if command -v cargo >/dev/null 2>&1; then
    CARGO="$(command -v cargo)"
  elif [ -x "$HOME/.cargo/bin/cargo" ]; then
    CARGO="$HOME/.cargo/bin/cargo"
  else
    echo "nexus-core: cargo not found; install Rust or set CARGO" >&2
    exit 2
  fi
fi

mkdir -p "$OUT"
"$CARGO" build --manifest-path "$ROOT/nexus_core/Cargo.toml" --release --locked
cp "$ROOT/nexus_core/target/release/nexus-core" "$OUT/nexus-core"
chmod +x "$OUT/nexus-core"
echo "nexus_core: built $OUT/nexus-core"
