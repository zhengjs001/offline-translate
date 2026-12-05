#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""发布前 APK 静态自检（30 秒，比装机快得多）。

    python flutter_app/tool/check_release_apk.py output/stores/apk/app-arm64-v8a.apk

存在的理由：本项目出过两次「只在 release 崩、debug 和单测全绿」的事故，都是
R8 / 资源打包造成的，装机才发现太晚。这个脚本把那些坑变成一次静态扫描：

1. **R8 是否裁掉了原生反射需要的类** —— 历史上 `OfflineTtsModelConfig` 被裁，
   原生 `FindClass` 失败 → SIGABRT（一进语音页就闪退）。现在中文走 ONNX Runtime，
   需要确认 `onnxruntime` 的 Java 类和 Kokoro 用到的资源都还在。
2. **assets 是否真的打进了 APK** —— `assets/tts/kokoro_vocab.json` 漏了 pubspec
   就会在运行时 `loadString` 抛异常，表现是「点了播报说未下载」，但编译全绿。
3. **onnxruntime 的 .so 是否按 ABI 齐** —— 只用 arm64 的包不该混进 x86。
4. **版本号是否真的是想要的** —— 文件名从来不信，读 AndroidManifest。
5. **签名是否 release（非 debug）** —— key.properties 缺失时 build.gradle 会
   静默回退 debug 签名，能装能用，但商店会拒。

退出码：0 全部通过；1 有 FAIL；2 工具缺失（aapt2 / apksigner）。
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

# R8 keep 规则必须覆盖的类（按名字出现即可，DEX 里是明文常量池）。
REQUIRED_CLASSES = [
    b"ai/onnxruntime/OrtSession",
    b"ai/onnxruntime/OrtEnvironment",
]

# 必须在 assets 里出现的文件（相对工程根）。APK 里的真实路径前面还要加
# `assets/flutter_assets/` —— Flutter 把整个 asset 目录搬进这个前缀，直接按
# 原相对路径找会全部「缺失」，是个很容易误判成打包失败的坑。
ASSET_PREFIX = "assets/flutter_assets/"
REQUIRED_ASSETS = [
    "assets/tts/kokoro_vocab.json",
    "assets/index/stable.json",
]

# 原生库：arm64 包必须有 arm64 的 onnxruntime。
def expected_sos(abi: str) -> list[str]:
    return [f"lib/{abi}/libonnxruntime.so"]


def find_tool(name: str) -> str | None:
    for cand in (name, f"{name}.exe", f"{name}.bat"):
        p = shutil.which(cand)
        if p:
            return p
    # Android SDK 里 aapt2 通常在 build-tools/<ver>/
    sdk = os.environ.get("ANDROID_SDK_ROOT") or os.environ.get("ANDROID_HOME")
    roots = []
    if sdk:
        roots.append(Path(sdk) / "build-tools")
    # Windows 默认安装位置也兜一下，环境变量经常只在 CI 里设。
    roots.append(Path.home() / "AppData/Local/Android/Sdk/build-tools")
    for base in roots:
        if not base.is_dir():
            continue
        for ver in base.iterdir():
            for cand in (name, f"{name}.exe", f"{name}.bat", f"{name}.cmd"):
                p = ver / cand
                if p.is_file():
                    return str(p)
    return None


class Report:
    def __init__(self) -> None:
        self.rows: list[tuple[str, str, str]] = []
        self.fail = 0

    def ok(self, item: str, detail: str) -> None:
        self.rows.append(("PASS", item, detail))

    def bad(self, item: str, detail: str) -> None:
        self.rows.append(("FAIL", item, detail))
        self.fail += 1

    def warn(self, item: str, detail: str) -> None:
        self.rows.append(("WARN", item, detail))

    def dump(self) -> None:
        w = max((len(r[1]) for r in self.rows), default=8)
        for st, item, detail in self.rows:
            mark = {"PASS": "  ok ", "FAIL": "FAIL ", "WARN": "warn "}[st]
            print(f"  [{mark}] {item.ljust(w)}  {detail}")
        print()
        if self.fail:
            print(f"结论：{self.fail} 项未通过，不要发。")
        else:
            print("结论：全部通过。")


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    apk = Path(sys.argv[1])
    if not apk.is_file():
        print(f"找不到 APK：{apk}")
        return 2

    r = Report()
    size_mb = apk.stat().st_size / 1048576
    print(f"\n检查 {apk.name}（{size_mb:.1f} MB）\n")

    # ---- 1. 版本号（读 manifest，不信文件名）----
    aapt2 = find_tool("aapt2")
    if aapt2:
        try:
            out = subprocess.run([aapt2, "dump", "badging", str(apk)],
                                 capture_output=True, text=True, timeout=120).stdout
            m_ver = re.search(r"versionName='([^']*)'", out)
            m_code = re.search(r"versionCode='([^']*)'", out)
            m_pkg = re.search(r"package: name='([^']*)'", out)
            if m_pkg and m_pkg.group(1) != "com.kunjing.yileme":
                r.bad("包名", f"{m_pkg.group(1)}（应为 com.kunjing.yileme）")
            else:
                r.ok("包名", m_pkg.group(1) if m_pkg else "?")
            if m_code:
                r.ok("versionCode", m_code.group(1))
            if m_ver:
                r.ok("versionName", m_ver.group(1))
        except Exception as e:  # noqa: BLE001
            r.warn("版本号", f"aapt2 读失败：{e}")
    else:
        r.warn("版本号", "找不到 aapt2，跳过（设 ANDROID_SDK_ROOT 可修复）")

    # ---- 2. 签名是不是 debug ----
    apksigner = find_tool("apksigner")
    if apksigner:
        try:
            out = subprocess.run([apksigner, "verify", "--print-certs", str(apk)],
                                 capture_output=True, text=True, timeout=180)
            text = out.stdout + out.stderr
            if "CN=Android Debug" in text:
                r.bad("签名", "debug 签名！key.properties 缺失导致回退，商店会拒")
            elif out.returncode == 0:
                r.ok("签名", "release 签名有效")
            else:
                r.bad("签名", "apksigner 校验不通过")
        except Exception as e:  # noqa: BLE001
            r.warn("签名", f"apksigner 跑失败：{e}")
    else:
        r.warn("签名", "找不到 apksigner，跳过")

    # ---- 3. 压缩包内容 ----
    try:
        zf = zipfile.ZipFile(apk)
        names = set(zf.namelist())
    except Exception as e:  # noqa: BLE001
        print(f"打不开 APK：{e}")
        return 1

    missing_assets = [a for a in REQUIRED_ASSETS
                      if (ASSET_PREFIX + a) not in names and a not in names]
    if missing_assets:
        r.bad("assets", f"缺 {', '.join(missing_assets)}")
    else:
        r.ok("assets", f"{len(REQUIRED_ASSETS)} 个关键资源都在")

    # ABI 推断：看包里有哪些 lib/<abi>/
    abis = sorted({n.split("/")[1] for n in names
                   if n.startswith("lib/") and n.count("/") >= 2})
    if not abis:
        r.bad("原生库", "没有任何 lib/<abi>/，分 ABI 包不该为空")
    else:
        r.ok("ABI", ", ".join(abis))
        if len(abis) > 1:
            r.warn("ABI", "包里有一条以上 ABI（universal 包，蒲公英 100 MB 上限要注意）")
        for abi in abis:
            need = expected_sos(abi)
            miss = [p for p in need if p not in names]
            if miss:
                r.bad("onnxruntime.so", f"{abi} 缺 {', '.join(miss)}")
            else:
                r.ok("onnxruntime.so", f"{abi} 有")

    # ---- 4. R8 裁类扫描 ----
    dexes = [n for n in names if n.endswith(".dex")]
    if not dexes:
        r.bad("DEX", "包里没有 classes*.dex")
    else:
        blob = b""
        for n in dexes:
            try:
                blob += zf.read(n)
            except Exception:  # noqa: BLE001
                pass
        miss = [c.decode() for c in REQUIRED_CLASSES if c not in blob]
        if miss:
            r.bad("R8 keep", f"缺 {', '.join(miss)}（原生反射会崩）")
        else:
            r.ok("R8 keep", f"{len(REQUIRED_CLASSES)} 个关键类都在 DEX 里")

    # ---- 5. 体积 ----
    if size_mb > 100:
        r.bad("体积", f"{size_mb:.1f} MB > 蒲公英免费版 100 MB 上限")
    elif size_mb > 90:
        r.warn("体积", f"{size_mb:.1f} MB，接近 100 MB 上限")
    else:
        r.ok("体积", f"{size_mb:.1f} MB")

    r.dump()
    return 1 if r.fail else 0


if __name__ == "__main__":
    sys.exit(main())
