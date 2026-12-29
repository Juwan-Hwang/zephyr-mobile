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

# 契约 §26.f / §24.e：`script`（覆写脚本）与 `unlock`（解锁检测）按需打开：ZEPHYR_OHOS_FEATURES=script,unlock。
# 默认不带（CI 的 ohos 作业没有 libclang / cmake 保证，也不一定有 rustc ≥ 1.91）：overrideScriptSupported() = false、
# 没有 unlock 导出，ArkTS 侧按 typeof 判断后整块隐藏。rquickjs-sys、aws-lc-sys 对 *-linux-ohos 走 bindgen：
# 需要 libclang（clang-sys 按 LIBCLANG_PATH 找），并让 bindgen 用 OHOS sysroot 解析 C 头文件。
FEATURES=${ZEPHYR_OHOS_FEATURES:-}
if [[ -n $FEATURES ]]; then
  LLVM_ROOT=${OHOS_LLVM_ROOT:-$OHOS_TOOLS/llvm19-root}
  if [[ -z ${LIBCLANG_PATH:-} ]]; then
    for d in "$LLVM_ROOT/usr/lib/llvm-19/lib" /usr/lib/llvm-*/lib "$OHOS_NDK_HOME/llvm/lib"; do
      if compgen -G "$d/libclang*.so*" >/dev/null; then export LIBCLANG_PATH=$d; break; fi
    done
  fi
  [[ -n ${LIBCLANG_PATH:-} ]] || { echo "build.sh: 带 $FEATURES 需要 libclang（设 LIBCLANG_PATH，或不设 ZEPHYR_OHOS_FEATURES）" >&2; exit 1; }
  export LD_LIBRARY_PATH="$LIBCLANG_PATH:$LLVM_ROOT/usr/lib/aarch64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=$OHOS_NDK_HOME/sysroot"
fi

# unlock 的 TLS 用 aws-lc-sys：OpenHarmony 目标只能走它的 CMake 构建器（要 cmake / ninja 和 OHOS SDK 的 build/cmake/ohos.toolchain.cmake）。
# aws-lc-sys 默认取 $OHOS_NDK_HOME/native/build/cmake（期望 SDK 根目录）；这里 OHOS_NDK_HOME 是 native 目录（napi-build-ohos 也要它，
# 不能去掉），所以显式给 CMAKE_TOOLCHAIN_FILE_<target>。工具链文件按自身位置 ../.. 找 llvm / sysroot / oh-uni-package.json：
# NDK 自带 build/cmake 时直接用；aarch64 Linux 主机的混合 NDK（env.sh）没有，就在 native/build/ohos-native 拼一个
# （build 复制 SDK 的 cmake 目录——不用符号链接，免得 CMAKE_CURRENT_LIST_DIR 解析回 SDK；llvm / sysroot → 混合 NDK）。
if [[ ",$FEATURES," == *,unlock,* ]]; then
  # pip 装的 cmake：bin/cmake 是 Python 包装（要 PYTHONPATH），真二进制在 cmake/data/bin；bin/ninja 是真二进制。
  P=$OHOS_TOOLS/pycmake
  [[ -d $P/cmake/data/bin ]] && export PATH="$P/cmake/data/bin:$PATH"
  [[ -x $P/bin/ninja ]] && export PATH="$PATH:$P/bin"
  command -v cmake >/dev/null || { echo "build.sh: unlock 需要 cmake（pip install --target \$OHOS_TOOLS/pycmake cmake ninja）" >&2; exit 1; }
  command -v ninja >/dev/null && export CMAKE_GENERATOR=${CMAKE_GENERATOR:-Ninja}
  if [[ -z ${CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos:-} ]]; then
    if [[ -f $OHOS_NDK_HOME/build/cmake/ohos.toolchain.cmake ]]; then
      export CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos=$OHOS_NDK_HOME/build/cmake/ohos.toolchain.cmake
    else
      SDK_CMAKE=${OHOS_SDK_CMAKE:-$( { ls -d "$OHOS_TOOLS"/sdk-*/linux/native/build 2>/dev/null || true; } | sort | tail -1)}
      [[ -f $SDK_CMAKE/cmake/ohos.toolchain.cmake ]] || { echo "build.sh: 找不到 OHOS SDK 的 build/cmake/ohos.toolchain.cmake（设 OHOS_SDK_CMAKE）" >&2; exit 1; }
      H=$NATIVE/build/ohos-native
      rm -rf "$H"; mkdir -p "$H"
      mkdir -p "$H/build" && cp -r "$SDK_CMAKE/cmake" "$H/build/"
      ln -sfn "$OHOS_NDK_HOME/llvm" "$H/llvm"
      ln -sfn "$OHOS_NDK_HOME/sysroot" "$H/sysroot"
      ln -sfn "$OHOS_NDK_HOME/oh-uni-package.json" "$H/oh-uni-package.json"
      export CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos=$H/build/cmake/ohos.toolchain.cmake
    fi
  fi
fi

# clash-prism-script 0.3.1 要 rustc ≥ 1.91：默认工具链更旧时改用已装的 1.92.0（RUSTUP_TOOLCHAIN 可覆盖）。
if [[ -n $FEATURES && -z ${RUSTUP_TOOLCHAIN:-} ]]; then
  minor=$(rustc --version | sed -E 's/^rustc 1\.([0-9]+).*/\1/')
  if (( minor < 91 )); then export RUSTUP_TOOLCHAIN=1.92.0; fi
fi

cd "$HERE"
cargo build --release --target aarch64-unknown-linux-ohos ${FEATURES:+--features "$FEATURES"}
# 尊重 CARGO_TARGET_DIR（沙箱里放 /tmp：/workspace 是 juicefs，lld 链接主机 build script 时偶发 SIGBUS）。
SO=${CARGO_TARGET_DIR:-$HERE/target}/aarch64-unknown-linux-ohos/release/libcore_ohos.so
mkdir -p "$NATIVE/out/arm64-v8a"
cp "$SO" "$NATIVE/out/arm64-v8a/libcore_ohos.so"
"$NATIVE/scripts/check-ohos-so.sh" --arch arm64 "$NATIVE/out/arm64-v8a/libcore_ohos.so"
