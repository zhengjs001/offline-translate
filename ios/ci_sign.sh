#!/usr/bin/env bash
# GitHub Actions macOS runner 上导入 iOS 签名材料 + 生成 ExportOptions.plist。
# 由 .github/workflows/ios-build.yml 调用，所有敏感值走环境变量（GitHub Secrets）。
set -euo pipefail

KEYCHAIN_PATH="${RUNNER_TEMP:-/tmp}/app-signing.keychain-db"
KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-ci-temp-password}"

echo "==> 创建临时钥匙串"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

echo "==> 导入分发证书 (.p12)"
printf '%s' "$APPLE_CERT_P12_BASE64" | base64 --decode > "${RUNNER_TEMP:-/tmp}/cert.p12"
security import "${RUNNER_TEMP:-/tmp}/cert.p12" \
  -P "$APPLE_CERT_PASSWORD" \
  -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH"
security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security list-keychain -d user -s "$KEYCHAIN_PATH"

echo "==> 导入描述文件 (.mobileprovision)"
PROFILE_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
mkdir -p "$PROFILE_DIR"
printf '%s' "$APPLE_PROFILE_BASE64" | base64 --decode > "$PROFILE_DIR/profile.mobileprovision"

echo "==> 生成 ExportOptions.plist（method=$EXPORT_METHOD）"
if [ "$EXPORT_METHOD" = "appstore" ]; then
  SRC="ios/ExportOptions-appstore.plist"
else
  SRC="ios/ExportOptions-adhoc.plist"
fi
sed -e "s/__TEAM_ID__/${APPLE_TEAM_ID}/g" \
    -e "s/__PROFILE_NAME__/${APPLE_PROFILE_NAME}/g" \
    "$SRC" > ios/ExportOptions.plist

echo "==> 注入 DEVELOPMENT_TEAM（工程 pbxproj 未配置，自动签名需要）"
if ! grep -q 'DEVELOPMENT_TEAM' ios/Flutter/Release.xcconfig; then
  echo "DEVELOPMENT_TEAM = ${APPLE_TEAM_ID}" >> ios/Flutter/Release.xcconfig
fi

echo "==> 签名材料就绪"
security find-identity -v -p codesigning "$KEYCHAIN_PATH" || true
