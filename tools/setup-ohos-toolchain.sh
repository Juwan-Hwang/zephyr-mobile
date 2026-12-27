#!/usr/bin/env bash
# 安装鸿蒙（OpenHarmony）原生构建工具链，供 tools/build-mihomo.sh ohos 与 apps/harmony/native/core-ohos/build.sh 使用。
#   tools/setup-ohos-toolchain.sh [目标目录]        默认 ${OHOS_TOOLS:-$HOME/.cache/zephyr-ohos}
# 装两样，都按 SHA256 钉死，已装且校验过的跳过（CI 用 actions/cache 缓存整个目标目录）：
#   1) go-patch go1.27.3（openharmony-command-package/go-patch v1.27.3 预编译包，GOOS=openharmony，arm64 c-shared 走 TLSDESC）
#      → <目标>/go-ohos/go（即 GO_OHOS_ROOT；含 ohos-scripts/cc-arm64，它按 OHOS_NDK_HOME 调 SDK 的 clang）
#   2) OpenHarmony 6.1-Release SDK 的 native 组件（API 23，native 6.1.0.31：llvm/bin + sysroot）
#      → <目标>/ohos-sdk/native（即 OHOS_NDK_HOME）
#      SDK 只发整包（ohos-sdk-windows_linux-public.tar.gz，约 2.5 GB），下载后核对整包 SHA256（不符退出 1），只解出 native-*.zip。默认走 GitHub 镜像 openharmony-rs/ohos-sdk（拆成 .aa/.ab 两段），
#      失败再走华为云 repo.huaweicloud.com；OHOS_SDK_MIRROR=huaweicloud 只走华为云。
# 主机：Linux x86_64、macOS（arm64 / x86_64）完整支持（SDK 的 llvm 只有这些主机的版本）。
#   Linux aarch64（D 的沙箱）：go-patch 照装；SDK 的 llvm 是 x86_64 的跑不了，只取 sysroot，llvm/bin 链到 OHOS_HOST_LLVM
#   （如 Debian clang-19 的 /usr/lib/llvm-19，同 apps/harmony/docs/M0.md 的混合 NDK）；没给 OHOS_HOST_LLVM 就报错退出。
# 结束时打印 GO_OHOS_ROOT / OHOS_NDK_HOME；在 GitHub Actions 里同时写入 ${GITHUB_ENV}。
#
# 注意（2026-12-28 核对）：go-patch 在 2026-12-01 重新上传过 v1.27.3 的全部资产（patch_sha256 35eb154b…），
# apps/harmony/docs/M0.md 记的 linux-arm64 SHA256 e1165792… 是那之前的包，现在的 linux-arm64 是 0f377056…。
# 下面钉的是当前资产；上游再换包会在这里校验失败（而不是悄悄换工具链），届时核对 release 的 SHA256SUMS 后更新。
set -euo pipefail
DEST=${1:-${OHOS_TOOLS:-$HOME/.cache/zephyr-ohos}}
mkdir -p "$DEST"; DEST=$(cd "$DEST" && pwd)

GO_VER=go1.27.3
GO_URL=https://github.com/openharmony-command-package/go-patch/releases/download/v1.27.3
GO_PATCH_SHA=35eb154bfb544f121f1b7ee9af22c494fc1771986f96cd6b30177485da51f688
SDK_VER=6.1
SDK_FILE=ohos-sdk-windows_linux-public.tar.gz
SDK_SHA=b833b75a64ee46bbd7880921abbb49b733ec5c8171b6684c9b524d57f624cee0
SDK_GH=https://github.com/openharmony-rs/ohos-sdk/releases/download/v${SDK_VER}
SDK_HW=https://repo.huaweicloud.com/openharmony/os/${SDK_VER}-Release
MAC_FILE=ohos-sdk-mac-public.tar.gz
MAC_SHA=71176812af5b891a5ee690584b55a8dd9fc3d57ba52d837206a31445d13eaf80
MAC_M1_FILE=L2-SDK-MAC-M1-PUBLIC.tar.gz
MAC_M1_SHA=7d54a52d1b3835548347d042ef5d8d21ef97e3043c8e5f48005745817c000cc3

os=$(uname -s); arch=$(uname -m)
case "$os/$arch" in
  Linux/x86_64) HOST=linux-amd64; GO_SHA=299fdb111a37ef6517a14518adb6fc0fdb5192f045248de815808817dc9f6fc4;;
  Linux/aarch64) HOST=linux-arm64; GO_SHA=0f37705683d5ed8ec97101a5f5ddf6cb874306bd00aadb65093cb62a02330b48;;
  Darwin/arm64) HOST=darwin-arm64; GO_SHA=54d2993af8facd6000db8c39f656bbc7d53098427be233ef260cb5e6f8ca20b0;;
  Darwin/x86_64) HOST=darwin-amd64; GO_SHA=9736bc78abdb96d2bd72b08000682161ed41b8c80580ff9b00141269686253a0;;
  *) echo "不支持的主机 $os/$arch" >&2; exit 1;;
esac

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
fetch() { curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 30 "$@"; }

# ---- 1) go-patch ----
GOR=$DEST/go-ohos/go
go_ok() {
  [[ -x $GOR/bin/go && -x $GOR/ohos-scripts/cc-arm64 && -f $GOR/BUILD-INFO.json ]] || return 1
  grep -q "\"patch_sha256\": \"${GO_PATCH_SHA}\"" "$GOR/BUILD-INFO.json" || return 1
  [[ $(GOTOOLCHAIN=local GOROOT=$GOR "$GOR/bin/go" env GOVERSION) == "$GO_VER" ]] || return 1
  grep -qx openharmony/arm64 <<<"$(GOTOOLCHAIN=local GOROOT=$GOR "$GOR/bin/go" tool dist list)"
}
if go_ok; then
  echo "go-patch ${GO_VER}（${HOST}）已装：$GOR"
else
  echo "== 下载 go-patch ${GO_VER}.${HOST}.tar.gz"
  rm -rf "$DEST/go-ohos"; mkdir -p "$DEST/go-ohos"
  tgz=$DEST/go-ohos/go.tar.gz
  fetch -o "$tgz" "$GO_URL/${GO_VER}.${HOST}.tar.gz"
  got=$(sha256 "$tgz" | awk '{print $1}')
  if [[ $got != "$GO_SHA" ]]; then
    echo "错误：go-patch SHA256 不符：得到 ${got}，期望 ${GO_SHA}（上游换包了？核对 $GO_URL/SHA256SUMS）" >&2
    rm -f "$tgz"; exit 1
  fi
  tar -xzf "$tgz" -C "$DEST/go-ohos"; rm -f "$tgz"
  go_ok || { echo "错误：go-patch 解包后校验失败（版本 / openharmony/arm64 目标 / ohos-scripts）" >&2; exit 1; }
  echo "go-patch 已装：$GOR"
fi

# ---- 2) OpenHarmony SDK native ----
NDK=$DEST/ohos-sdk/native
ndk_ok() {
  [[ -d $NDK/sysroot/usr/lib/aarch64-linux-ohos && -x $NDK/llvm/bin/clang && -x $NDK/llvm/bin/llvm-readelf ]] || return 1
  [[ -f $NDK/oh-uni-package.json ]] && grep -q '"apiVersion"' "$NDK/oh-uni-package.json"
}

# 下载 SDK 整包到 $1（多个 URL = 依次拼接，GitHub 镜像拆成了 .aa/.ab），核对 SHA256 = $2。
get_sdk() {
  local out=$1 want=$2 got; shift 2
  ( for u in "$@"; do fetch "$u"; done ) >"$out" || return 1
  got=$(sha256 "$out" | awk '{print $1}')
  [[ $got == "$want" ]] || { echo "SDK SHA256 不符：得到 ${got}，期望 ${want}" >&2; return 1; }
}

if ndk_ok; then
  echo "OpenHarmony SDK native 已装：$NDK"
else
  rm -rf "$DEST/ohos-sdk"; mkdir -p "$DEST/ohos-sdk"
  case $HOST in
    darwin-arm64) file=$MAC_M1_FILE; want=$MAC_M1_SHA; pat='*/native-darwin-*.zip'; urls_gh=("$SDK_GH/$file");;
    darwin-amd64) file=$MAC_FILE; want=$MAC_SHA; pat='*/native-darwin-*.zip'; urls_gh=("$SDK_GH/$file");;
    *) file=$SDK_FILE; want=$SDK_SHA; pat='linux/native-linux-*.zip'; urls_gh=("$SDK_GH/$file.aa" "$SDK_GH/$file.ab");;
  esac
  [[ $os == Darwin ]] && pat='*native-darwin-*.zip'   # mac 包目录层级不固定，按文件名匹配
  tarball=$DEST/ohos-sdk/$file; ok=0
  if [[ ${OHOS_SDK_MIRROR:-github} != huaweicloud ]]; then
    echo "== 下载 OpenHarmony ${SDK_VER} SDK（GitHub 镜像 openharmony-rs/ohos-sdk，约 2.5 GB）"
    if get_sdk "$tarball" "$want" "${urls_gh[@]}"; then ok=1; else echo "GitHub 镜像失败，改走华为云" >&2; fi
  fi
  if [[ $ok == 0 ]]; then
    echo "== 下载 OpenHarmony ${SDK_VER} SDK（华为云 ${SDK_HW}/${file}）"
    get_sdk "$tarball" "$want" "$SDK_HW/$file" || { rm -rf "$DEST/ohos-sdk"; exit 1; }
  fi
  # 只解出 native 组件的 zip（GNU tar 要 --wildcards，bsdtar 默认就按通配匹配）
  mkdir -p "$DEST/ohos-sdk/.dl"
  wc=(); grep -q GNU <<<"$(tar --version 2>/dev/null)" && wc=(--wildcards)
  tar -xzf "$tarball" -C "$DEST/ohos-sdk/.dl" "${wc[@]}" "$pat"
  rm -f "$tarball"
  zip=$(find "$DEST/ohos-sdk/.dl" -name 'native-*.zip' | head -1)
  [[ -n $zip ]] || { echo "错误：SDK 包里没找到 native-*.zip" >&2; exit 1; }
  echo "解压 $(basename "$zip")"
  if [[ $HOST == linux-arm64 ]]; then
    unzip -q "$zip" 'native/sysroot/*' 'native/oh-uni-package.json' -d "$DEST/ohos-sdk"
  else
    unzip -q "$zip" -d "$DEST/ohos-sdk"
  fi
  rm -rf "$DEST/ohos-sdk/.dl" "$NDK/build-tools" "$NDK/docs"   # CI 缓存不需要 cmake/ninja 与文档
  if [[ $HOST == linux-arm64 ]]; then
    # 混合 NDK：SDK sysroot + 主机 LLVM（SDK 的 llvm 只有 x86_64 / macOS 版）。
    L=${OHOS_HOST_LLVM:?Linux aarch64 需要 OHOS_HOST_LLVM（主机 LLVM 根目录，如 /usr/lib/llvm-19）}
    mkdir -p "$NDK/llvm/bin"
    for t in clang clang++ ld.lld lld llvm-ar llvm-nm llvm-readelf llvm-objdump llvm-strip llvm-ranlib; do
      [[ -e $L/bin/$t ]] && ln -sfn "$L/bin/$t" "$NDK/llvm/bin/$t"
    done
  fi
  # 与 SDK 一致的目标 clang 包装（SDK 自带的 aarch64-unknown-linux-ohos-clang 在 linux/mac 包里都有；混合 NDK 才需要补）
  if [[ ! -x $NDK/llvm/bin/aarch64-unknown-linux-ohos-clang ]]; then
    for cc in clang clang++; do
      cat >"$NDK/llvm/bin/aarch64-unknown-linux-ohos-$cc" <<EOW
#!/bin/sh
exec "$NDK/llvm/bin/$cc" --target=aarch64-linux-ohos --sysroot="$NDK/sysroot" -D__MUSL__ -fuse-ld=lld "\$@"
EOW
      chmod +x "$NDK/llvm/bin/aarch64-unknown-linux-ohos-$cc"
    done
  fi
  ndk_ok || { echo "错误：SDK native 解压后不完整（缺 llvm/bin/clang、llvm-readelf 或 sysroot）" >&2; exit 1; }
  echo "OpenHarmony SDK native 已装：${NDK}（$(grep -o '"version": *"[^"]*"' "$NDK/oh-uni-package.json")）"
fi

echo "GO_OHOS_ROOT=$GOR"
echo "OHOS_NDK_HOME=$NDK"
if [[ -n ${GITHUB_ENV:-} ]]; then
  { echo "GO_OHOS_ROOT=$GOR"; echo "OHOS_NDK_HOME=$NDK"; echo "OHOS_LLVM_BIN=$NDK/llvm/bin"; } >>"$GITHUB_ENV"
fi
