#!/usr/bin/env bash
# 真机调试一键脚本（必须在**你自己的终端**里跑，不能在 WorkBuddy 会话里跑）。
#
# 为什么要你手动跑：WorkBuddy 的命令沙箱把 `sandbox-exec` 整层禁掉了，
# Xcode 解析 SwiftPM 依赖（google_mlkit 三个插件）必须用它，
# 于是 `xcodebuild` / `flutter build ios` 一律挂在
#   "Could not resolve package dependencies: sandbox-exec: sandbox_apply: Operation not permitted"
#
# 用法：
#   bash tool/debug_ios_local.sh                 # 默认 debug，目标=当前连接的第一台真机
#   bash tool/debug_ios_local.sh <设备UDID> debug
#   bash tool/debug_ios_local.sh <设备UDID> release   # 崩溃只在 release 复现时用这个
#
# 前置条件：Xcode → Settings → Accounts 里 383990061@qq.com 必须是已登录状态
#（当前凭据失效，报 "missing Xcode-Token"，自动签名会失败）；手机解锁并信任本机。
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

DEV="${1:-}"
MODE="${2:-debug}"
LOG=/tmp/yileme-debug.log
CFG_BEGIN='// --- begin local-dev-signing ---'
CFG_END='// --- end local-dev-signing ---'
TEAM=F6W2BVSFVS

# 设备 id 有两套：devicectl 用 coredevice 标识（CB5ACABC-…），
# flutter/xcodebuild 用真 UDID（00008020-…）。别混用，否则 flutter run 报
# "No supported devices found with name or id matching"。
if [ -z "$DEV" ]; then
  DEV=$(flutter devices --machine 2>/dev/null | python3 -c '
import json,sys
try:
    for d in json.load(sys.stdin):
        if d.get("targetPlatform","").startswith("ios") and d.get("sdk","").startswith("iOS"):
            print(d["id"]); break
except Exception:
    pass
')
fi
if [ -z "$DEV" ]; then
  echo "喂，没有已连接的真机。先插线、解锁、信任本机。" >&2
  flutter devices 2>&1 | sed -n '1,10p' >&2
  exit 1
fi
echo "==> 目标设备: $DEV    构建模式: $MODE"
echo "==> 日志: $LOG"

# 1) 把开发签名写进 xcconfig（不改 pbxproj，和 CI 的 ci-signing 同一手法）
inject() {
  local cfg="$1"
  [ -f "$cfg" ] || return 0
  awk -v b="$CFG_BEGIN" -v e="$CFG_END" '
    $0==b {skip=1} skip && $0==e {skip=0; next} !skip' "$cfg" > "$cfg.tmp"
  mv "$cfg.tmp" "$cfg"
  cat >> "$cfg" <<EOF

$CFG_BEGIN
CODE_SIGN_STYLE = Automatic
DEVELOPMENT_TEAM = $TEAM
CODE_SIGN_IDENTITY = Apple Development
$CFG_END
EOF
  echo "    签名已注入 $(basename "$cfg")"
}
inject ios/Flutter/Debug.xcconfig
inject ios/Flutter/Release.xcconfig

# 2) 依赖
flutter pub get
( cd ios && pod install )

# 3) 跑起来（tee 到日志，便于事后回看）
set +e
if [ "$MODE" = "release" ]; then
  flutter run -d "$DEV" --release 2>&1 | tee "$LOG"
else
  flutter run -d "$DEV" --debug 2>&1 | tee "$LOG"
fi
RC=${PIPESTATUS[0]}
set -e

echo
# 变量后面别直接跟全角标点：bash 会把全角分号当成变量名的一部分，
# 报 "RC?: unbound variable"（CI 脚本里踩过同一个坑）。
echo "==> flutter run 退出码 ${RC}, 日志已存 ${LOG}"
echo "==> 日志中疑似错误行数: $(grep -cE 'Error|error|Exception|崩溃' "$LOG" 2>/dev/null || echo 0)"
