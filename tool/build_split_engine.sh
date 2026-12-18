#!/usr/bin/env bash
# Builds the real Llama split helper from the pinned llama.cpp branch.
# Usage: tool/build_split_engine.sh [linux|android|all]
# Requires cmake, ninja, and for Android the NDK 29 toolchain.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WHAT="${1:-all}"
SRC="$ROOT/native/split_engine"

"$ROOT/tool/fetch_split_engine.sh"

build_linux() {
  local build="$ROOT/build/split_engine_linux"
  cmake -S "$SRC" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null
  cmake --build "$build" -j 4
  echo "split_engine: built $build/libnexus_split.so"
}

find_ndk() {
  if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
    echo "$ANDROID_NDK_HOME"
    return
  fi
  for base in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/nexus-build/android-sdk" "$HOME/Android/Sdk"; do
    [ -n "$base" ] && [ -d "$base/ndk/29.0.14206865" ] && {
      echo "$base/ndk/29.0.14206865"
      return
    }
  done
  return 1
}

build_android() {
  local ndk
  ndk="$(find_ndk)" || {
    echo "split_engine: NDK 29.0.14206865 not found; set ANDROID_NDK_HOME" >&2
    exit 2
  }
  local toolchain="$ndk/build/cmake/android.toolchain.cmake"
  local strip="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
  local jni="$ROOT/android/app/src/main/jniLibs"
  mkdir -p "$jni/arm64-v8a" "$jni/x86_64"
  for abi in arm64-v8a x86_64; do
    local build="$ROOT/build/split_engine_android_arm64"
    if [ "$abi" = "x86_64" ]; then build="$ROOT/build/split_engine_android_x64"; fi
    cmake -S "$SRC" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_TOOLCHAIN_FILE="$toolchain" -DANDROID_ABI="$abi" \
      -DANDROID_PLATFORM=android-24 >/dev/null
    cmake --build "$build" -j 4
    "$strip" --strip-unneeded -o "$jni/$abi/libnexus_split.so" "$build/libnexus_split.so"
    echo "split_engine: built $jni/$abi/libnexus_split.so"
  done
}

case "$WHAT" in
  linux) build_linux ;;
  android) build_android ;;
  all) build_linux; build_android ;;
  *) echo "usage: $0 [linux|android|all]" >&2; exit 2 ;;
esac
