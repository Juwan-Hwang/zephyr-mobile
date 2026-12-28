#!/usr/bin/env bash
# kernels-proto 体积 / 链接测量（本地与 CI 共用）。
#   kernels-proto/measure.sh linux        linux/<本机架构> 纯 Go 可执行文件：只有 mihomo vs mihomo+sing-box，并做启动冒烟（init 冲突、两内核同进程起停）
#   kernels-proto/measure.sh android      android/arm64 c-shared（需 ANDROID_NDK_HOME）：两个变体的 .so 体积
#   kernels-proto/measure.sh ios          ios/arm64 c-archive（macOS + Xcode）：两个变体的 .a 体积
#   kernels-proto/measure.sh vet          GOOS=android GOARCH=arm64、CGO_ENABLED=0 的 go vet（类型检查；ios、android/amd64 必须 cgo 外部链接，由各自子命令真编）
# 结果写到 out/summary-<子命令>.md 并打印；设了 $SUMMARY（CI 里是 $GITHUB_STEP_SUMMARY）时也追加过去。
set -euo pipefail
cd "$(dirname "$0")"
export GOTOOLCHAIN=local GOFLAGS=-mod=mod
MIHOMO_TAGS="with_gvisor"
# sing-box experimental/libbox 移动端 tags（cmd/internal/build_libbox：sharedTags 去掉 with_naive_outbound，见 FINDINGS.md）
SB_TAGS="with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_usbip,with_openvpn,with_openconnect,http2legacy,badlinkname,tfogo_checklinkname0,with_tailscale,ts_omit_logtail,ts_omit_ssh,ts_omit_drive,ts_omit_taildrop,ts_omit_webclient,ts_omit_doctor,ts_omit_capture,ts_omit_kube,ts_omit_aws,ts_omit_synology,ts_omit_bird"
SBV=$(go list -m -f '{{.Version}}' github.com/sagernet/sing-box)
MV=$(go list -m -f '{{.Version}}' github.com/metacubex/mihomo)
LDF="-s -w -buildid= -checklinkname=0 -X github.com/sagernet/sing-box/constant.Version=${SBV#v} -X github.com/metacubex/mihomo/constant.Version=$MV"
OUT=${OUT:-$PWD/out}; mkdir -p "$OUT"
# 不打补丁时 combined 一启动就 panic：mihomo 的 metacubex/tailscale 与 libbox（native_shell_session.go 无条件
# 引 protocol/tailscale/tailssh，with_gvisor 即链进）的 sagernet/tailscale 重复 expvar.Publish。见 patch-expvar.sh。
if [[ ${NO_PATCH:-} != 1 ]]; then
  PMOD=$(./patch-expvar.sh "$OUT/patched"); export GOFLAGS="-mod=mod -modfile=$PMOD"
fi
FINAL_SUMMARY=${SUMMARY:-}
SUMMARY=$OUT/summary-${1:-none}.md; : > "$SUMMARY"
finish() { cat "$SUMMARY"; [[ -z $FINAL_SUMMARY ]] || cat "$SUMMARY" >> "$FINAL_SUMMARY"; }
trap finish EXIT
size() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1"; }
mb() { awk -v b="$1" 'BEGIN{printf "%.2f MiB", b/1048576}'; }
row() { # 名称 文件
  local s; s=$(size "$2"); echo "| $1 | $s | $(mb "$s") |" >> "$SUMMARY"
}
delta() { local a b; a=$(size "$1"); b=$(size "$2"); echo "| 增量（sing-box） | $((b-a)) | $(mb $((b-a))) |" >> "$SUMMARY"; }
case "${1:-}" in
linux)
  CGO_ENABLED=0 go build -buildvcs=false -trimpath -tags "nosingbox,$MIHOMO_TAGS" -ldflags "$LDF" -o "$OUT/mihomo-only" .
  CGO_ENABLED=0 go build -buildvcs=false -trimpath -tags "$SB_TAGS" -ldflags "$LDF" -o "$OUT/combined" .
  { echo "### linux/$(go env GOARCH) 纯 Go 可执行文件（-s -w -trimpath）"; echo "| 变体 | 字节 | |"; echo "|---|---|---|"; } >> "$SUMMARY"
  row "只有 mihomo" "$OUT/mihomo-only"; row "mihomo + sing-box" "$OUT/combined"; delta "$OUT/mihomo-only" "$OUT/combined"
  # 启动冒烟：init 是否重复注册 panic，两个内核能否在同一进程里起停。
  # mihomo：只有 DIRECT、不开监听端口、不用 GEO 规则（避免下载 mmdb）；sing-box：只有 direct 出站、无入站。
  HOME_DIR=$OUT/smoke; mkdir -p "$HOME_DIR"
  printf 'mode: direct\nlog-level: warning\nipv6: false\nproxies: []\nrules:\n  - MATCH,DIRECT\n' > "$HOME_DIR/mihomo.yaml"
  echo '{"log":{"level":"warn"},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}' > "$HOME_DIR/singbox.json"
  smoke() { # 说明 命令…
    local rc=0 o; o=$(cd "$HOME_DIR" && HOME=$HOME_DIR timeout 60 "$@" 2>&1) || rc=$?
    { echo "- \`${*#$OUT/}\` → 退出码 $rc"; echo '```'; echo "$o" | tail -15; echo '```'; } >> "$SUMMARY"
    [[ $rc == 0 ]] || SMOKE_FAIL=1
  }
  SMOKE_FAIL=0
  echo "启动冒烟：" >> "$SUMMARY"
  smoke "$OUT/mihomo-only"
  smoke "$OUT/combined"
  smoke "$OUT/combined" mihomo "$HOME_DIR/mihomo.yaml"
  smoke "$OUT/combined" singbox "$HOME_DIR/singbox.json"
  smoke "$OUT/combined" check "$HOME_DIR/singbox.json"
  smoke "$OUT/combined" both "$HOME_DIR/mihomo.yaml" "$HOME_DIR/singbox.json"
  [[ $SMOKE_FAIL == 0 ]] || { echo "启动冒烟：**失败**" >> "$SUMMARY"; exit 1; }
  ;;
android)
  NDK=${ANDROID_NDK_HOME:?需要 ANDROID_NDK_HOME}
  TC=$(echo "$NDK"/toolchains/llvm/prebuilt/*/bin)
  for v in mihomo-only combined; do
    tags=$SB_TAGS; [[ $v == mihomo-only ]] && tags="nosingbox,$MIHOMO_TAGS"
    CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC="$TC/aarch64-linux-android26-clang" \
      go build -buildvcs=false -trimpath -tags "$tags" -ldflags "$LDF -extldflags=-Wl,-z,max-page-size=16384" \
      -buildmode=c-shared -o "$OUT/android-$v.so" .
  done
  { echo "### android/arm64 c-shared（NDK clang，-s -w，16 KB 页）"; echo "| 变体 | 字节 | |"; echo "|---|---|---|"; } >> "$SUMMARY"
  row "只有 mihomo" "$OUT/android-mihomo-only.so"; row "mihomo + sing-box" "$OUT/android-combined.so"
  delta "$OUT/android-mihomo-only.so" "$OUT/android-combined.so"
  gzip -9 -k -f "$OUT/android-mihomo-only.so" "$OUT/android-combined.so"
  row "只有 mihomo（gzip -9，≈APK 内压缩后）" "$OUT/android-mihomo-only.so.gz"; row "mihomo + sing-box（gzip -9）" "$OUT/android-combined.so.gz"
  "$TC/llvm-nm" -D --defined-only "$OUT/android-combined.so" | grep -E ' (zm|zs)_' >> "$SUMMARY" || true
  ;;
ios)
  SDK=$(xcrun --sdk iphoneos --show-sdk-path); CCX=$(xcrun --sdk iphoneos -f clang)
  for v in mihomo-only combined; do
    tags=$SB_TAGS; [[ $v == mihomo-only ]] && tags="nosingbox,$MIHOMO_TAGS"
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$CCX" CGO_CFLAGS="-isysroot $SDK -target arm64-apple-ios17.0" \
      CGO_LDFLAGS="-isysroot $SDK -target arm64-apple-ios17.0" \
      go build -buildvcs=false -trimpath -tags "$tags" -ldflags "$LDF" -buildmode=c-archive -o "$OUT/ios-$v.a" .
  done
  { echo "### ios/arm64 c-archive（-s -w；.a 未经 App 链接器死代码消除，只作相对比较）"; echo "| 变体 | 字节 | |"; echo "|---|---|---|"; } >> "$SUMMARY"
  row "只有 mihomo" "$OUT/ios-mihomo-only.a"; row "mihomo + sing-box" "$OUT/ios-combined.a"; delta "$OUT/ios-mihomo-only.a" "$OUT/ios-combined.a"
  ;;
vet)
  # 只有 android/arm64：android/amd64 与 ios 在 CGO_ENABLED=0 下直接报 “requires external (cgo) linking”，
  # 那两个目标由 android / ios 子命令带 cgo 真编。
  CGO_ENABLED=0 GOOS=android GOARCH=arm64 go vet -tags "$SB_TAGS" . && echo "GOOS=android GOARCH=arm64 CGO_ENABLED=0 go vet（mihomo + sing-box）：通过" >> "$SUMMARY"
  ;;
*) echo "用法：$0 linux|android|ios|vet" >&2; exit 2 ;;
esac
