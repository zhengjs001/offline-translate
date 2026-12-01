#!/usr/bin/env bash
# 自动安装 APK —— 专治 ColorOS / MIUI 等定制 ROM 的安装确认弹窗。
#
# 为什么需要这个：
#   这些 ROM 会拦截 adb install，弹「手机已有相同的版本，是否重新安装」→
#   「安装 / 退出安装」两层确认。安装界面是安全窗口，uiautomator dump 直接
#   返回 "null root node returned by UiTestAutomationBridge"，拿不到控件位置；
#   包校验开关（package_verifier_enable / verifier_verify_adb_installs）全部
#   关掉也没用 —— 这是 ROM 自己的行为，adb 层面绕不过去。
#
# 做法：
#   install 丢后台跑，主循环盯 mCurrentFocus；一旦前台是系统安装器，就按屏幕
#   比例点两处确认（先点「安装」：首次安装直接生效，在「相同版本」弹窗上则落在
#   弹窗下方空白，无副作用；再点「重新安装」进入安装页，再点一次「安装」）。
#
# 用法：
#   tool/dev_install.sh                      # 装默认 release 包
#   tool/dev_install.sh build/xxx.apk        # 指定 APK
#   SERIAL=1ba7bb6e tool/dev_install.sh      # 多设备时指定序列号
#
# 换机型需要微调比例：点一次弹窗后截图量一下按钮位置，改下面三个 *_X / *_Y。

set -uo pipefail

APK="${1:-build/app/outputs/flutter-apk/app-release.apk}"
PKG="${PKG:-com.kunjing.yileme}"
INSTALLER_PKG="${INSTALLER_PKG:-com.android.packageinstaller}"

# --- 选设备 ---------------------------------------------------------------
if [ -z "${SERIAL:-}" ]; then
  devs=$(adb devices | awk 'NR>1 && $2=="device"{print $1}')
  cnt=$(printf '%s\n' "$devs" | grep -c . || true)
  if [ "$cnt" -eq 0 ]; then echo "没有连接的设备"; exit 1; fi
  if [ "$cnt" -gt 1 ]; then
    echo "检测到多台设备，请用 SERIAL=<序列号> 指定："
    printf '  %s\n' $devs
    exit 1
  fi
  SERIAL="$devs"
fi
ADB=(adb -s "$SERIAL")

[ -f "$APK" ] || { echo "找不到 APK：$APK"; exit 1; }

# --- 分辨率与点击位置（比例坐标）------------------------------------------
SIZE=$("${ADB[@]}" shell wm size | tr -d '\r' | sed 's/.*: //')
W=${SIZE%x*}
H=${SIZE#*x}
if ! [ "$W" -gt 0 ] 2>/dev/null || ! [ "$H" -gt 0 ] 2>/dev/null; then
  echo "读不到屏幕分辨率：$SIZE"; exit 1
fi

# 「安装」按钮：水平居中、约 85.8% 高（实测 720x1600 上按钮占 1296~1444，
# 点 83.3% 会落在上边缘无效区，看着像「点了没反应」）。
INSTALL_X=$((W * 500 / 1000)); INSTALL_Y=$((H * 858 / 1000))
# 「重新安装」按钮：约 71.6% 宽、54.6% 高（与左「取消」同一行，x 差得远，点不串）。
REINST_X=$((W * 716 / 1000));  REINST_Y=$((H * 546 / 1000))

echo "设备 $SERIAL   ${W}x${H}"
echo "安装 $APK"

# 清掉可能僵死的旧安装器界面：上一次 adb install 被中断时，它会停在
# 「安装」页但底层 session 已死，此时怎么点都没反应。
"${ADB[@]}" shell am force-stop "$INSTALLER_PKG" >/dev/null 2>&1
sleep 1

# --- 后台安装 + 自动确认 ---------------------------------------------------
LOG="${TMPDIR:-/tmp}/yileme_install.log"
"${ADB[@]}" install -r -d "$APK" > "$LOG" 2>&1 &
pid=$!

taps=0
for i in $(seq 1 180); do
  focus=$("${ADB[@]}" shell dumpsys window 2>/dev/null | grep -m1 'mCurrentFocus' | tr -d '\r')
  case "$focus" in
    *packageinstaller*|*PackageInstaller*)
      # 顺序很关键：先「安装」（首次安装直接生效；相同版本弹窗下落在空白处），
      # 再「重新安装」（进入安装页），最后再「安装」。
      "${ADB[@]}" shell input tap "$INSTALL_X" "$INSTALL_Y"
      sleep 0.6
      "${ADB[@]}" shell input tap "$REINST_X" "$REINST_Y"
      sleep 1.0
      "${ADB[@]}" shell input tap "$INSTALL_X" "$INSTALL_Y"
      taps=$((taps + 1))
      echo "  [${i}s] 自动确认安装弹窗（第 ${taps} 次）"
      ;;
  esac
  kill -0 "$pid" 2>/dev/null || break
  sleep 1
done

wait "$pid"; rc=$?

# --- 校验 -----------------------------------------------------------------
if "${ADB[@]}" shell pm list packages 2>/dev/null | tr -d '\r' | grep -qx "package:$PKG"; then
  echo "安装完成（adb 退出码 $rc，自动确认 ${taps} 次）"
  "${ADB[@]}" shell dumpsys package "$PKG" 2>/dev/null | tr -d '\r' \
    | grep -E 'versionCode=|lastUpdateTime=' | head -2 | sed 's/^ */  /'
  exit 0
fi

echo "安装未完成（adb 退出码 $rc）。日志："
tail -6 "$LOG" 2>/dev/null | sed 's/^/  /'
exit 1
