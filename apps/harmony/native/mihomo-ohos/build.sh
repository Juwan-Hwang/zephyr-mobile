#!/usr/bin/env bash
# 构建 libmihomo_ohos.so（aarch64-unknown-linux-ohos，release）并做 check-ohos-so 校验。
# 用法：apps/harmony/native/mihomo-ohos/build.sh   → apps/harmony/native/out/arm64-v8a/libmihomo_ohos.so
# libzmihomo.so 本身由 tools/build-mihomo.sh ohos 产出（A 的脚本），再拷到 native/out/arm64-v8a/（见 docs/M1-native-engine.md）。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NATIVE=$(cd "$HERE/.." && pwd)
source "$NATIVE/scripts/env.sh"
export PATH="$CARGO_HOME/bin:$PATH"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$OHOS_LLVM_BIN/aarch64-unknown-linux-ohos-clang
export CC_aarch64_unknown_linux_ohos=$OHOS_LLVM_BIN/aarch64-unknown-linux-ohos-clang
export AR_aarch64_unknown_linux_ohos=$OHOS_LLVM_BIN/llvm-ar
source "$NATIVE/scripts/host-cc.sh"

cd "$HERE"
node gen-dts.mjs --check
cargo build --release --target aarch64-unknown-linux-ohos
SO=${CARGO_TARGET_DIR:-$HERE/target}/aarch64-unknown-linux-ohos/release/libmihomo_ohos.so
mkdir -p "$NATIVE/out/arm64-v8a"
cp "$SO" "$NATIVE/out/arm64-v8a/libmihomo_ohos.so"
# libzmihomo.so 是 dlopen 的，不该出现在 DT_NEEDED 里（check-ohos-so 只放行 sysroot 库）。
"$NATIVE/scripts/check-ohos-so.sh" --arch arm64 --expect napi_register_module_v1 "$NATIVE/out/arm64-v8a/libmihomo_ohos.so"
