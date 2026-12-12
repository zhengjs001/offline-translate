#!/usr/bin/env bash
# 24 小时下载实验的「一键取证」。
#
# 用法（在 Git Bash 里，设备已连上）：
#   bash tool/dl_evidence.sh
#   bash tool/dl_evidence.sh 0123456789ABCDEF   # 多台设备时指定 serial
#
# 产出：output/_evidence/<时间戳>/ 下 7 个文件 + 屏上一段关键行统计。
#
# **为什么要在电脑边跑一次**：DiagLog 是排查「卡在哪一环」的唯一现场证据
# （哪个文件投递了、搬完了没、什么时候归位成 paused）。只截一张 UI 图，
# 回来只能靠猜；而 24 小时的现场不会等你。
set -uo pipefail
export MSYS_NO_PATHCONV=1

PKG=com.kunjing.yileme
SERIAL="${1:-}"
ADB="adb"
if [ -n "$SERIAL" ]; then ADB="adb -s $SERIAL"; fi

if ! $ADB get-state >/dev/null 2>&1; then
  echo "❌ 没有可用设备。先 adb devices 确认，或传 serial 作第一个参数。"
  exit 1
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
# 落在 flutter_app/output 下，不管从哪个目录调起来都一样。
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/output/_evidence/$STAMP"
mkdir -p "$OUT"
BASE="/sdcard/Android/data/$PKG/files"

echo "→ 采集到 $OUT"

# 1) 诊断日志（可能已轮转出 DiagLog.1.txt）
$ADB shell "cat $BASE/DiagLog.txt 2>/dev/null" | tr -d '\r' > "$OUT/DiagLog.txt"
$ADB shell "cat $BASE/DiagLog.1.txt 2>/dev/null" | tr -d '\r' > "$OUT/DiagLog.1.txt"
[ -s "$OUT/DiagLog.1.txt" ] || rm -f "$OUT/DiagLog.1.txt"   # 空文件不留

# 2) 系统下载器里还挂着什么（DownloadManager 的临时落点）
$ADB shell "ls -l $BASE/Download/kunjing-dl/ 2>/dev/null" | tr -d '\r' > "$OUT/dm_tmp.txt"

# 3) 系统下载库全量（排队 / 在跑 / 失败原因码都在这里）
$ADB shell "dumpsys download 2>/dev/null" | tr -d '\r' > "$OUT/dumpsys_download.txt"

# 4) 装的到底是哪一版（版本号不对，后面全部白分析）
$ADB shell "dumpsys package $PKG 2>/dev/null" \
  | grep -E "versionCode|versionName|lastUpdateTime|firstInstallTime" \
  | tr -d '\r' > "$OUT/pkg.txt"

# 5) 空间（`space` 类失败几乎都是这里不够）
$ADB shell "df -h /data /sdcard 2>/dev/null" | tr -d '\r' > "$OUT/df.txt"

# 6) 后台限制（MIUI 把 App 设成「限制」会让实验结论完全变味）
$ADB shell "dumpsys deviceidle whitelist 2>/dev/null | grep -i kunjing" \
  | tr -d '\r' > "$OUT/doze_whitelist.txt"

# 7) 关键行摘要
grep -E "\[dm\]|\[dl\]|\[app\]|\[net\]" "$OUT/DiagLog.txt" 2>/dev/null \
  | tail -200 | tr -d '\r' > "$OUT/key_lines.txt"

echo
echo "===== 关键计数 ====="
# `-F` 固定串：`[dm]` 在正则里是字符类，不转义会统计错。
while IFS='|' read -r label pat; do
  n=$(grep -cF "$pat" "$OUT/DiagLog.txt" 2>/dev/null || true)
  printf "  %-16s %s\n" "$label" "${n:-0}"
done <<'PAIRS'
L3 投递|[dm] 投递
L3 完成搬运|[dm] 完成搬运
L3 搬运失败|[dm] 搬运失败
L3 取消|[dm] 取消
僵死归位|[dl] 僵死归位
后台无字节|[dl] 后台会话
回前台|[app] 回前台
退后台|[app] 退后台
PAIRS
echo
echo "===== 最后 20 行 ====="
tail -20 "$OUT/DiagLog.txt" 2>/dev/null || echo "（没有日志：App 还没跑过这版，或日志被清）"
echo
echo "目录：$OUT"
