#!/usr/bin/env bash
# CI 用的鸿蒙 HAP 签名（#241 M4）。接口与私有仓库 zephyr-signing/harmony/sign-hap.sh 相同，
# 由 apps/harmony/tools/build-hmos.sh 以 "$ZEPHYR_SIGNING_DIR/sign-hap.sh <unsigned.hap> <signed.hap>" 调用。
# CI 把本文件拷成 $ZEPHYR_SIGNING_DIR/sign-hap.sh，并把 Secrets 解码到同一目录：
#   zephyr-release.p12            ← OHOS_SIGN_P12_BASE64
#   zephyr-release.cer            ← OHOS_SIGN_CERT_BASE64
#   zephyr-release-profile.p7b    ← OHOS_SIGN_PROFILE_BASE64
# 口令与别名只从环境变量读（OHOS_SIGN_P12_PASSWORD、OHOS_SIGN_KEY_ALIAS），不落盘、不进日志。
# 参数与私有 sign-hap.sh 一致：localSign、SHA256withECDSA、compatibleVersion 12、signCode 1；签完 verify-app。
# 环境：JAVA（≥17）、SIGN_JAR（SDK 的 hap-sign-tool.jar），build-hmos.sh 会传。
set -euo pipefail
IN=${1:?usage: sign-hap.sh <unsigned.hap> <signed.hap>}
OUT=${2:?usage: sign-hap.sh <unsigned.hap> <signed.hap>}
DIR=$(cd "$(dirname "$0")" && pwd)
: "${JAVA:?JAVA not set}" "${SIGN_JAR:?SIGN_JAR not set}"
: "${OHOS_SIGN_P12_PASSWORD:?OHOS_SIGN_P12_PASSWORD not set}" "${OHOS_SIGN_KEY_ALIAS:?OHOS_SIGN_KEY_ALIAS not set}"
for f in zephyr-release.p12 zephyr-release.cer zephyr-release-profile.p7b; do
  [[ -s $DIR/$f ]] || { echo "sign-hap: 缺签名材料 $f" >&2; exit 1; }
done
[[ -f $IN ]] || { echo "sign-hap: 找不到 $IN" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
"$JAVA" -jar "$SIGN_JAR" sign-app -mode localSign -signAlg SHA256withECDSA \
  -keyAlias "$OHOS_SIGN_KEY_ALIAS" -keyPwd "$OHOS_SIGN_P12_PASSWORD" \
  -keystoreFile "$DIR/zephyr-release.p12" -keystorePwd "$OHOS_SIGN_P12_PASSWORD" \
  -appCertFile "$DIR/zephyr-release.cer" -profileFile "$DIR/zephyr-release-profile.p7b" \
  -compatibleVersion 12 -signCode 1 -inFile "$IN" -outFile "$OUT"
V=$(mktemp -d)
trap 'rm -rf "$V"' EXIT
"$JAVA" -jar "$SIGN_JAR" verify-app -inFile "$OUT" -outCertChain "$V/chain.cer" -outProfile "$V/profile.p7b"
echo "sign-hap: 已签名并校验 $OUT"
