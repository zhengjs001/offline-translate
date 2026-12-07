#!/usr/bin/env bash
# 校验 android/libs 与 android/src/main/jniLibs 里的 sherpa-onnx 是否仍是
# 官方 v2.0.3 的**原样产物**。
#
# 为什么需要这个脚本
# ------------------
# 这里的 jar 和 so 不是 Gradle 依赖，是从 release 的
# `sherpa-onnx-static-link-onnxruntime-2.0.3.aar` 里**手拆**进仓库的
# （原因见 android/build.gradle.kts 的注释）。整条链路没有任何地方记录版本，
# 于是这几种错法都**不会让构建失败**：
#   * 拆成普通版 AAR → 多带一份 libonnxruntime.so，打包期才报
#     "2 files found with path 'lib/arm64-v8a/libonnxruntime.so'"；
#   * 只更新了 arm64 忘了 v7a → 两个 ABI 跑不同版本，只有 v7a 机器上怪；
#   * 拆错 release（1.13.x / 2.0.0 / 2.0.1）→ 能装上、能出声，行为细节不同。
# 上机听到怪音时再回头查就晚了，所以把哈希钉在这里。
#
# 用法
# ----
#   bash tool/verify_sherpa.sh          # 校验；不匹配 exit 2
#   bash tool/verify_sherpa.sh --print  # 只打印当前哈希（升级时用来更新基线）
#
# 基线来源（2026-12-07 实测，与官方 release 逐字节一致）
#   sherpa-onnx-static-link-onnxruntime-2.0.3.aar   39,999,115 B
#     classes.jar                          259,569 B  44b37e25…
#     jni/arm64-v8a/libsherpa-onnx-jni.so  24,914,464  ef745a6a…
#     jni/armeabi-v7a/…                    16,994,032  82e11562…
#
# 升级步骤（只在真的要换版本时做）
#   1. 下新 AAR，从里面取 classes.jar 与 jni/<abi>/libsherpa-onnx-jni.so；
#   2. 覆盖 libs/sherpa-onnx.jar 与 jniLibs/<abi>/；
#   3. `--print` 拿到新哈希，替换下面 EXPECTED 里的三行；
#   4. 安卓 TTS 全量回归（音色、中英混排、数字/日期归一化、长句）。
#   5. 顺带把 MeloTtsBridge 里 version 方法打出来的值，与这里写的版本对一次。

set -u

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PKG_DIR" || exit 1

VERSION="v2.0.3"

# 相对 PKG_DIR 的路径 | 期望 sha256 | 期望字节数
EXPECTED="
android/libs/sherpa-onnx.jar|44b37e25ca29e3f0c22fe855f8037b17192f22f2a8ce91358215f87c87353bfc|259569
android/src/main/jniLibs/arm64-v8a/libsherpa-onnx-jni.so|ef745a6a58fb5c4825aa636ce1f976166da09f85026ccddefedc5423186fa1b5|24914464
android/src/main/jniLibs/armeabi-v7a/libsherpa-onnx-jni.so|82e11562c966505839f2db2d3fe59060649a5a716943486e42e94d8c740953bf|16994032
"

# sha256sum 在 Git Bash / Linux 都有；macOS 只有 shasum。都没有就直接说清楚，
# 不要静默跳过 —— 跳过等于这个脚本什么都没验。
if command -v sha256sum >/dev/null 2>&1; then
  hash_of() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then
  hash_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
else
  echo "找不到 sha256sum / shasum，无法校验" >&2
  exit 3
fi

size_of() { wc -c <"$1" | tr -d ' '; }

PRINT_ONLY=0
[ "${1:-}" = "--print" ] && PRINT_ONLY=1

fail=0
warn=0

echo "sherpa-onnx 基线 $VERSION（$( [ $PRINT_ONLY -eq 1 ] && echo '打印模式' || echo '校验模式' )）"
echo

# ---- 1. 三个产物文件 ----
while IFS='|' read -r path want_hash want_size; do
  [ -z "${path:-}" ] && continue
  if [ ! -f "$path" ]; then
    printf '  MISSING  %s\n' "$path"
    fail=1
    continue
  fi
  got_size="$(size_of "$path")"
  got_hash="$(hash_of "$path")"

  if [ "$PRINT_ONLY" -eq 1 ]; then
    printf '  %s\n    %s  %s B\n' "$path" "$got_hash" "$got_size"
    continue
  fi

  if [ "$got_hash" = "$want_hash" ] && [ "$got_size" = "$want_size" ]; then
    printf '  OK       %-58s %s B\n' "$path" "$got_size"
  else
    printf '  MISMATCH %s\n' "$path"
    printf '             期望 %s  %s B\n' "$want_hash" "$want_size"
    printf '             实际 %s  %s B\n' "$got_hash" "$got_size"
    fail=1
  fi
done <<EOF
$EXPECTED
EOF

if [ "$PRINT_ONLY" -eq 1 ]; then
  echo
  echo "把上面三行的哈希/字节数替换到脚本的 EXPECTED 里。"
  exit 0
fi

# ---- 2. 静态链版不该自带 libonnxruntime.so ----
# 带了就会和 flutter_onnxruntime（Supertonic 用）同名，打包期直接撞版。
# 这条在 build.gradle.kts 里写成了「为什么必须 static-link」，这里是它的守卫。
extra_ort="$(find android/src/main/jniLibs -name 'libonnxruntime.so' 2>/dev/null)"
if [ -n "$extra_ort" ]; then
  echo
  echo "  FAIL     jniLibs 里出现了 libonnxruntime.so —— 拆的是普通版 AAR？"
  echo "$extra_ort" | sed 's/^/             /'
  fail=1
fi

# ---- 3. ABI 目录白名单 ----
# 本项目只发 arm64-v8a 与 armeabi-v7a。多出 x86/x86_64 不会报错，但会让
# 安装包白白变大（蒲公英 100 MB 上限，见工程记忆）。
for d in android/src/main/jniLibs/*/; do
  [ -d "$d" ] || continue
  abi="$(basename "$d")"
  case "$abi" in
    arm64-v8a|armeabi-v7a) ;;
    *)
      printf '  WARN     多出的 ABI 目录 %s（不打算发布却会被打进包，检查体积）\n' "$abi"
      warn=1
      ;;
  esac
done

echo
if [ "$fail" -ne 0 ]; then
  echo "结论：不一致。要么文件被换过，要么基线该更新（--print 取新值）。"
  exit 2
fi
if [ "$warn" -ne 0 ]; then
  echo "结论：产物与基线一致，但有上面标 WARN 的项。"
  exit 0
fi
echo "结论：三个产物与官方 $VERSION 一致。"
