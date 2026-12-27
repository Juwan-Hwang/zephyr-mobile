#!/usr/bin/env bash
# mihomo-ohos 主机测试：napi 层编成主机 Node.js 原生模块，配 tests/fake_zmihomo.c（zm_* 替身），node --test。
# 不需要鸿蒙设备、OHOS 工具链与 Go。用法：apps/harmony/native/mihomo-ohos/host-test.sh（沙箱里 CARGO_TARGET_DIR 放 /tmp）
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NATIVE=$(cd "$HERE/.." && pwd)
source "$NATIVE/scripts/env.sh"
[[ -n ${CARGO_HOME:-} ]] && export PATH="$CARGO_HOME/bin:$PATH"
source "$NATIVE/scripts/host-cc.sh"

cd "$HERE"
node gen-dts.mjs --check
HOST=$(rustc -vV | sed -n 's/^host: //p')
cargo build --target "$HOST"
T=${CARGO_TARGET_DIR:-$HERE/target}/$HOST/debug
LIB=$T/libmihomo_ohos.so
[[ -f $LIB ]] || LIB=$T/libmihomo_ohos.dylib
# 放在 target 目录旁（/workspace 是 juicefs 时 dlopen 映射其上的文件会 SIGBUS）
cp "$LIB" "$T/mihomo_ohos.node"
cc -shared -fPIC -O1 -o "$T/libzmihomo-fake.so" tests/fake_zmihomo.c
MIHOMO_OHOS_NODE="$T/mihomo_ohos.node" ZMIHOMO_FAKE="$T/libzmihomo-fake.so" node --test "$HERE"/tests/*.test.mjs
