#!/usr/bin/env bash
# 交叉编译 core-mobile 为 Android .so（arm64-v8a / armeabi-v7a / x86_64），输出到 apps/android/core-engine/src/main/jniLibs。
# 需要 ANDROID_NDK_HOME 与 cargo-ndk（cargo install cargo-ndk）。CI 与本地均用此脚本。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$ROOT/apps/android/core-engine/src/main/jniLibs}
ABIS=${ABIS:-"arm64-v8a armeabi-v7a x86_64"}
cd "$ROOT/core-mobile"
for abi in $ABIS; do
  case $abi in arm64-v8a) t=aarch64-linux-android;; armeabi-v7a) t=armv7-linux-androideabi;; x86_64) t=x86_64-linux-android;; x86) t=i686-linux-android;; esac
  rustup target add "$t" >/dev/null
done
# feature script（契约 §26.f）：rquickjs-sys 对 Android 目标用 bindgen 现生成绑定，需要 libclang（LIBCLANG_PATH 或系统 LLVM）；
# 给 clang 指 NDK sysroot（cargo-ndk 新版本也会设，这里显式设一遍，不依赖其版本）。
if [ -n "${ANDROID_NDK_HOME:-}" ]; then
  NDK_SYSROOT=
  for d in "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/sysroot; do [ -d "$d" ] && NDK_SYSROOT=$d && break; done
  if [ -n "$NDK_SYSROOT" ]; then
    for t in aarch64_linux_android armv7_linux_androideabi x86_64_linux_android i686_linux_android; do
      export "BINDGEN_EXTRA_CLANG_ARGS_${t}=--sysroot=${NDK_SYSROOT}"
    done
  fi
fi
ARGS=(); for abi in $ABIS; do ARGS+=(-t "$abi"); done
cargo ndk "${ARGS[@]}" --platform 26 -o "$OUT" build --release --lib
find "$OUT" -name '*.so' -exec ls -la {} \;
