#!/usr/bin/env bash
# 用 App Store Connect API Key 在 macOS runner 上自动生成分发证书与 App Store 描述文件。
# 适用于「没有 Mac、也不想手工做证书」的场景：只要给 Admin 权限的 ASC Team Key。
#
# 需要的环境变量（GitHub Secrets）：
#   ASC_API_KEY_BASE64  AuthKey_XXX.p8 的 base64
#   ASC_KEY_ID          Key ID
#   ASC_ISSUER_ID       Issuer ID
#   APPLE_TEAM_ID       Team ID（10 位）
# 运行环境：GitHub Actions macos-15 runner（需要 security / plutil / fastlane）
set -euo pipefail

: "${ASC_API_KEY_BASE64:?缺少 ASC_API_KEY_BASE64}"
: "${ASC_KEY_ID:?缺少 ASC_KEY_ID}"
: "${ASC_ISSUER_ID:?缺少 ASC_ISSUER_ID}"
: "${APPLE_TEAM_ID:?缺少 APPLE_TEAM_ID}"

BUNDLE_ID="${BUNDLE_ID:-com.kunjing.yileme}"
PROFILE_NAME_WANT="${PROFILE_NAME_WANT:-Yileme AppStore}"
TMP="${RUNNER_TEMP:-/tmp}"
KEYCHAIN_PATH="$TMP/auto-signing.keychain-db"
KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-ci-temp-password}"

echo "==> 创建临时钥匙串"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security list-keychain -d user -s "$KEYCHAIN_PATH"

echo "==> 写入 ASC API Key（.p8 + api_key.json）"
mkdir -p "$HOME/.appstoreconnect/private_keys"
P8="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
python3 -c 'import base64,os,sys; sys.stdout.buffer.write(base64.b64decode(os.environ["ASC_API_KEY_BASE64"]))' > "$P8"
chmod 600 "$P8"

API_JSON="$TMP/asc_api_key.json"
cat > "$API_JSON" <<EOF
{"key_id":"${ASC_KEY_ID}","issuer_id":"${ASC_ISSUER_ID}","key":"${P8}","in_house":false}
EOF
chmod 600 "$API_JSON"

echo "==> fastlane cert：生成 Apple Distribution 证书"
mkdir -p "$PWD/certs"
fastlane run cert \
  api_key_path:"$API_JSON" \
  output_path:"$PWD/certs" \
  keychain_path:"$KEYCHAIN_PATH" \
  keychain_password:"$KEYCHAIN_PASSWORD" \
  generate_apple_certs:true \
  force:false

# cert 安装进 keychain 后要放开分区列表，否则 codesign 取不到私钥
security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null
security find-identity -v -p codesigning "$KEYCHAIN_PATH"

echo "==> fastlane sigh：生成 App Store 描述文件"
mkdir -p "$PWD/profiles"
fastlane run sigh \
  api_key_path:"$API_JSON" \
  app_identifier:"$BUNDLE_ID" \
  output_path:"$PWD/profiles" \
  provisioning_name:"$PROFILE_NAME_WANT" \
  force:true

PROFILE_FILE=$(ls "$PWD/profiles"/*.mobileprovision 2>/dev/null | head -1)
[ -n "$PROFILE_FILE" ] || { echo "[FAIL] sigh 没有产出 .mobileprovision" >&2; exit 1; }

# 描述文件必须装到 Xcode 找得到的位置
PROFILE_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
mkdir -p "$PROFILE_DIR"
cp "$PROFILE_FILE" "$PROFILE_DIR/ci.mobileprovision"

# 从描述文件里读真实名称（ExportOptions 要填名称，不是文件名）
PROFILE_REAL_NAME=$(security cms -D -i "$PROFILE_FILE" | plutil -extract Name raw - 2>/dev/null || echo "$PROFILE_NAME_WANT")
echo "    描述文件名称: $PROFILE_REAL_NAME"
{
  echo "PROFILE_REAL_NAME=$PROFILE_REAL_NAME"
  echo "PROFILE_FILE=$PROFILE_FILE"
} >> "${GITHUB_ENV:-/dev/null}"

echo "==> 生成 ExportOptions.plist（app-store / manual）"
cat > ios/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>teamID</key>
	<string>${APPLE_TEAM_ID}</string>
	<key>provisioningProfiles</key>
	<dict>
		<key>${BUNDLE_ID}</key>
		<string>${PROFILE_REAL_NAME}</string>
	</dict>
	<key>uploadSymbols</key>
	<true/>
	<key>uploadBitcode</key>
	<false/>
</dict>
</plist>
EOF

echo "==> 注入 DEVELOPMENT_TEAM"
if ! grep -q 'DEVELOPMENT_TEAM' ios/Flutter/Release.xcconfig 2>/dev/null; then
  echo "DEVELOPMENT_TEAM = ${APPLE_TEAM_ID}" >> ios/Flutter/Release.xcconfig
fi

echo "==> 导出证书 p12（供之后切回 manual 模式复用，避免反复消耗证书配额）"
EXPORT_PASS="${CERT_EXPORT_PASSWORD:-ci-export-pass}"
if security export -k "$KEYCHAIN_PATH" -t identities -f pkcs12 \
     -P "$EXPORT_PASS" -o "$TMP/ios_dist.p12" 2>/dev/null; then
  echo "    p12 已导出: $TMP/ios_dist.p12"
  echo "SIGNING_EXPORT_OK=1" >> "${GITHUB_ENV:-/dev/null}"
else
  echo "    [WARN] p12 导出失败，不影响本次构建，但下次仍会新建证书" >&2
  echo "SIGNING_EXPORT_OK=0" >> "${GITHUB_ENV:-/dev/null}"
fi

echo "[OK] 自动签名材料就绪"
