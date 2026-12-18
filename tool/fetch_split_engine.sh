#!/usr/bin/env bash
# Fetches the pinned llama.cpp branch used by the real split helper.
# The branch nodea-sh/llama.cpp llama-model-layer-range adds
# llama_model_params.layer_start/layer_end for the Llama path.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/native/split_engine"
LLAMA="$SRC/third_party/llama.cpp"
LLAMA_COMMIT="c841f35e48957dae98e006f80831d6d6df16f8eb"
LLAMA_REPO="https://github.com/nodea-sh/llama.cpp.git"

if [ -f "$LLAMA/CMakeLists.txt" ] &&
   [ "$(git -C "$LLAMA" rev-parse HEAD 2>/dev/null || true)" = "$LLAMA_COMMIT" ]; then
  echo "split_engine: llama.cpp $LLAMA_COMMIT already present"
  exit 0
fi
if [ -d "$LLAMA/.git" ]; then
  git -C "$LLAMA" fetch --depth 8 origin llama-model-layer-range || true
  git -C "$LLAMA" fetch --depth 1 origin "$LLAMA_COMMIT" || true
  git -C "$LLAMA" checkout --detach "$LLAMA_COMMIT"
else
  rm -rf "$LLAMA"
  mkdir -p "$(dirname "$LLAMA")"
  git clone --filter=blob:none --no-checkout "$LLAMA_REPO" "$LLAMA"
  git -C "$LLAMA" fetch --depth 8 origin llama-model-layer-range
  git -C "$LLAMA" checkout --detach "$LLAMA_COMMIT"
fi
echo "split_engine: llama.cpp at $LLAMA_COMMIT"
