#!/usr/bin/env bash
# core-ohos 主机测试：把 napi 薄层编成主机的 Node.js 原生模块（napi-ohos 在 linux-gnu / macOS 上链接 Node 的 N-API），
# 用 node --test 跑 tests/*.test.mjs。不需要鸿蒙设备与 OHOS 工具链（只需 Rust 与 Node ≥ 18）。
# 用法：apps/harmony/native/core-ohos/host-test.sh        （CARGO_TARGET_DIR 可覆盖，沙箱建议 /tmp/...）
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NATIVE=$(cd "$HERE/.." && pwd)
source "$NATIVE/scripts/env.sh"
[[ -n ${CARGO_HOME:-} ]] && export PATH="$CARGO_HOME/bin:$PATH"
source "$NATIVE/scripts/host-cc.sh"

cd "$HERE"
node gen-bindings.mjs --check
HOST=$(rustc -vV | sed -n 's/^host: //p')
# ZEPHYR_OHOS_FEATURES=script,unlock 同 build.sh；默认不开（测试按开着的 feature 核对门控导出）
FEATURES=${ZEPHYR_OHOS_FEATURES:-}
cargo build --target "$HOST" ${FEATURES:+--features "$FEATURES"}
T=${CARGO_TARGET_DIR:-$HERE/target}/$HOST/debug
LIB=$T/libcore_ohos.so
[[ -f $LIB ]] || LIB=$T/libcore_ohos.dylib
# 放在 target 目录旁（沙箱里 /workspace 是 juicefs，dlopen 映射其上的文件会 SIGBUS，target 要放 /tmp）
cp "$LIB" "$T/core_ohos.node"
CORE_OHOS_FEATURES="$FEATURES" CORE_OHOS_NODE="$T/core_ohos.node" node --test "$HERE"/tests/*.test.mjs
