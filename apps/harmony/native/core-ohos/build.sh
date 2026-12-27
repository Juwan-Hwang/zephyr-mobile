#!/usr/bin/env bash
# 构建 libcore_ohos.so（aarch64-unknown-linux-ohos，release）并做 check-ohos-so 校验。
# 用法：apps/harmony/native/core-ohos/build.sh   → 产物拷到 apps/harmony/native/out/arm64-v8a/libcore_ohos.so
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NATIVE=$(cd "$HERE/.." && pwd)
source "$NATIVE/scripts/env.sh"
export PATH="$CARGO_HOME/bin:$PATH"

# 目标链接器：NDK 里的 aarch64-unknown-linux-ohos-clang 已带 --target/--sysroot/-fuse-ld=lld。
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$OHOS_LLVM_BIN/aarch64-unknown-linux-ohos-clang
export CC_aarch64_unknown_linux_ohos=$OHOS_LLVM_BIN/aarch64-unknown-linux-ohos-clang
export AR_aarch64_unknown_linux_ohos=$OHOS_LLVM_BIN/llvm-ar

# 主机（build.rs / proc-macro）的 cc：见 scripts/host-cc.sh。
source "$NATIVE/scripts/host-cc.sh"

cd "$HERE"
cargo build --release --target aarch64-unknown-linux-ohos
# 尊重 CARGO_TARGET_DIR（沙箱里放 /tmp：/workspace 是 juicefs，lld 链接主机 build script 时偶发 SIGBUS）。
SO=${CARGO_TARGET_DIR:-$HERE/target}/aarch64-unknown-linux-ohos/release/libcore_ohos.so
mkdir -p "$NATIVE/out/arm64-v8a"
cp "$SO" "$NATIVE/out/arm64-v8a/libcore_ohos.so"
"$NATIVE/scripts/check-ohos-so.sh" --arch arm64 "$NATIVE/out/arm64-v8a/libcore_ohos.so"
