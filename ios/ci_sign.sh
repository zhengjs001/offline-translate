#!/usr/bin/env bash
# GitHub Actions macOS runner 上导入 iOS 签名材料 + 生成 ExportOptions.plist + 注入手动签名配置。
# 由 .github/workflows/ios-build.yml 调用，所有敏感值走环境变量（GitHub Secrets）。
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}"
KEYCHAIN_PATH="$WORK/app-signing.keychain-db"
KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-ci-temp-password}"

echo "==> 创建临时钥匙串"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" || true
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

echo "==> 导入分发证书 (.p12)"
printf '%s' "$APPLE_CERT_P12_BASE64" | tr -d '\n' | base64 --decode > "$WORK/cert.p12"
security import "$WORK/cert.p12" \
  -P "$APPLE_CERT_PASSWORD" \
  -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH"
security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

# 关键：把临时钥匙串**追加**到用户搜索列表，而不是替换掉。
# 直接 -s "$KEYCHAIN_PATH" 会把 login.keychain-db 挤掉，后续 pod install / codesign 会找不到系统信任链。
EXISTING_KEYCHAINS=$(security list-keychains -d user | tr -d '"')
# shellcheck disable=SC2086
security list-keychains -d user -s "$KEYCHAIN_PATH" $EXISTING_KEYCHAINS

echo "==> 导入描述文件 (.mobileprovision)"
PROFILE_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
mkdir -p "$PROFILE_DIR"
printf '%s' "$APPLE_PROFILE_BASE64" | tr -d '\n' | base64 --decode > "$PROFILE_DIR/$(uuidgen).mobileprovision"

# 注意：$VAR 后面不能直接跟中文/全角括号。runner 的 locale 是 C，
# bash 会把 `）` 的首字节当成变量名的一部分，报 "EXPORT_METHOD?: unbound variable"。
echo "==> 生成 ExportOptions.plist（method=${EXPORT_METHOD}）"
if [ "$EXPORT_METHOD" = "appstore" ]; then
  SRC="ios/ExportOptions-appstore.plist"
else
  SRC="ios/ExportOptions-adhoc.plist"
fi
sed -e "s/__TEAM_ID__/${APPLE_TEAM_ID}/g" \
    -e "s/__PROFILE_NAME__/${APPLE_PROFILE_NAME}/g" \
    "$SRC" > ios/ExportOptions.plist
cat ios/ExportOptions.plist

# ---------------------------------------------------------------------------
# 把签名设置写进目标级 xcconfig。
# 优先级顺序是「目标 build settings > 目标 xcconfig > 工程 build settings > 工程 xcconfig」，
# 而 Flutter 模板在**工程级**写死了 "CODE_SIGN_STYLE = Automatic" 和
# "CODE_SIGN_IDENTITY[sdk=iphoneos*] = iPhone Developer"，CI 用 p12 手动签名会被它们覆盖，
# 报 "does not match any valid, non-expired signing certificate"。
# 写进 Release.xcconfig 正好压在工程级之上，且不用改 pbxproj。
# ---------------------------------------------------------------------------
CFG="ios/Flutter/Release.xcconfig"
echo "==> 注入手动签名配置到 $CFG"
awk '/^\/\/ --- begin ci-signing ---$/{skip=1}
     skip && /^\/\/ --- end ci-signing ---$/{skip=0; next}
     !skip' "$CFG" > "$CFG.tmp"
mv "$CFG.tmp" "$CFG"
cat >> "$CFG" <<EOF
// --- begin ci-signing ---
CODE_SIGN_STYLE = Manual
DEVELOPMENT_TEAM = ${APPLE_TEAM_ID}
CODE_SIGN_IDENTITY = Apple Distribution
PROVISIONING_PROFILE_SPECIFIER = ${APPLE_PROFILE_NAME}
// --- end ci-signing ---
EOF
cat "$CFG"

echo "==> 签名材料就绪"
security find-identity -v -p codesigning "$KEYCHAIN_PATH" || true
echo "--- 已安装的描述文件 ---"
for p in "$PROFILE_DIR"/*.mobileprovision; do
  [ -f "$p" ] || continue
  security cms -D -i "$p" 2>/dev/null | plutil -extract Name raw - 2>/dev/null || echo "  (无法解析 $p)"
done
