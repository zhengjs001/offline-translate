#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 TTS 方案 B 的两个资源包镜像到自有魔搭仓库（方案文档 §3.12）。

    python tool/mirror_models.py fetch      # 下载（断点续传），落到 staging
    python tool/mirror_models.py verify     # 逐文件核对字节 + SHA256
    python tool/mirror_models.py manifest   # 生成 manifest.json 与 README 对照表
    python tool/mirror_models.py upload     # 上传到魔搭（需先 modelscope login）
    python tool/mirror_models.py probe      # 对远端 tag 做 Range 探活

设计约束（不是可选项）：

1. **字节数与 SHA256 硬编码自上游 LFS 元数据**，不从下载结果反推 ——
   拿文件自己算的哈希去校验它自己，等于没有校验。
2. **本地目录结构 = 仓库结构**，因为 App 端用 `Uri.resolve(f.path)` 相对
   manifest 所在目录拼地址，权重必须与 manifest 同目录。
3. **文件路径不以 `/` 开头**，否则 Uri.resolve 会跳到域名根。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_STAGING = REPO_ROOT.parent / ".mirror_staging"

HF_BASE = "https://hf-mirror.com"
MS_BASE = "https://www.modelscope.cn/models"
MS_NAMESPACE = os.environ.get("MODELSCOPE_NAMESPACE", "zhengjs008")
MS_REPO = "yileme-tts"
TAG = "tts-v1.0.0"
CHUNK = 1 << 20

# (上游仓库, 上游路径, 目标相对路径, 字节, sha256 或 None)
# sha256 为 None 的是小 json（上游未走 LFS），manifest 阶段现算并固化。
PACKAGES: dict[str, dict] = {
    "tts.moss-nano-int8": {
        "version": "1.0.0",
        "license": "Apache-2.0",
        "upstream": "REALBITS/MOSS-TTS-Nano-100M-ONNX-int8 @ 23fd1979"
        " + OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX",
        "files": [
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "moss_tts_prefill.onnx",
             "moss_tts_prefill.onnx", 477742,
             "25409338ab270f9cad4faea12e5ae9ee29dbc3cacb8ee9eafbc16fc85706b095"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "moss_tts_decode_step.onnx",
             "moss_tts_decode_step.onnx", 489413,
             "854d6d905f230e58b03fd12ca9a930d852086db231d10c00d21fb66f8a567aee"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "moss_tts_global_shared_int8.data",
             "moss_tts_global_shared_int8.data", 110512128,
             "b127207a2274826b113fd3f2c4917ef366535c3324dd0f8fe95d6355626a85bb"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "moss_tts_local_fixed_sampled_frame.onnx",
             "moss_tts_local_fixed_sampled_frame.onnx", 744178,
             "3baf66aac8bb52e4d7adc9204299a4947788b100efdd07af198f117a59f120a6"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "moss_tts_local_fixed_sampled_frame_int8.data",
             "moss_tts_local_fixed_sampled_frame_int8.data", 84974592,
             "dbbdde4c10bf59e7d63087c6688ca18bad46088d5e4c8c0b7d9e858304d44aa4"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "tokenizer.model",
             "tokenizer.model", 470897,
             "c353ee1479b536bf414c1b247f5542b6607fb8ae91320e5af1781fee200fddff"),
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "tts_browser_onnx_meta.json",
             "tts_browser_onnx_meta.json", 4487, None),
            # 18 个内置音色的预编码 RVQ codes，不能省（§3.3.1 约束 2）
            ("REALBITS/MOSS-TTS-Nano-100M-ONNX-int8", "browser_poc_manifest.json",
             "browser_poc_manifest.json", 503354, None),
            ("OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX", "moss_audio_tokenizer_decode_full.onnx",
             "codec/moss_audio_tokenizer_decode_full.onnx", 681902,
             "0fbbafe3fd4afa2a019af5c5ced204af6e2d1db044fa40f021525d2aee95b4ac"),
            ("OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX", "moss_audio_tokenizer_decode_step.onnx",
             "codec/moss_audio_tokenizer_decode_step.onnx", 351400,
             "9527c86a29e1837edec1f74db57d5eeaadb3a715af3382703566460afed25855"),
            ("OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX", "moss_audio_tokenizer_decode_shared.data",
             "codec/moss_audio_tokenizer_decode_shared.data", 44198912,
             "e69d52e0f4e84ca27850557ee54face46632d3a5a16c89bd246c7c408466dcad"),
            ("OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX", "codec_browser_onnx_meta.json",
             "codec/codec_browser_onnx_meta.json", 17036, None),
        ],
    },
    "tts.supertonic-3": {
        "version": "1.0.0",
        "license": "OpenRAIL-M",
        "upstream": "Supertone/supertonic-3",
        "files": [
            ("Supertone/supertonic-3", "onnx/text_encoder.onnx",
             "onnx/text_encoder.onnx", 36416150,
             "c7befd5ea8c3119769e8a6c1486c4edc6a3bc8365c67621c881bbb774b9902ff"),
            ("Supertone/supertonic-3", "onnx/duration_predictor.onnx",
             "onnx/duration_predictor.onnx", 3700147,
             "c3eb91414d5ff8a7a239b7fe9e34e7e2bf8a8140d8375ffb14718b1c639325db"),
            ("Supertone/supertonic-3", "onnx/vector_estimator.onnx",
             "onnx/vector_estimator.onnx", 256534781,
             "883ac868ea0275ef0e991524dc64f16b3c0376efd7c320af6b53f5b780d7c61c"),
            ("Supertone/supertonic-3", "onnx/vocoder.onnx",
             "onnx/vocoder.onnx", 101424195,
             "085de76dd8e8d5836d6ca66826601f615939218f90e519f70ee8a36ed2a4c4ba"),
            ("Supertone/supertonic-3", "onnx/tts.json", "onnx/tts.json", 8253, None),
            ("Supertone/supertonic-3", "onnx/unicode_indexer.json",
             "onnx/unicode_indexer.json", 277676, None),
            ("Supertone/supertonic-3", "voice_styles/F1.json", "voice_styles/F1.json", 292046, None),
            ("Supertone/supertonic-3", "voice_styles/F2.json", "voice_styles/F2.json", 292423, None),
            ("Supertone/supertonic-3", "voice_styles/F3.json", "voice_styles/F3.json", 290794, None),
            ("Supertone/supertonic-3", "voice_styles/F4.json", "voice_styles/F4.json", 291808, None),
            ("Supertone/supertonic-3", "voice_styles/F5.json", "voice_styles/F5.json", 291479, None),
            ("Supertone/supertonic-3", "voice_styles/M1.json", "voice_styles/M1.json", 291748, None),
            ("Supertone/supertonic-3", "voice_styles/M2.json", "voice_styles/M2.json", 292055, None),
            ("Supertone/supertonic-3", "voice_styles/M3.json", "voice_styles/M3.json", 290198, None),
            ("Supertone/supertonic-3", "voice_styles/M4.json", "voice_styles/M4.json", 291522, None),
            ("Supertone/supertonic-3", "voice_styles/M5.json", "voice_styles/M5.json", 291469, None),
        ],
    },
}


def repo_rel(pid: str, ver: str) -> Path:
    """tts.moss-nano-int8 + 1.0.0 → packages/tts/moss-nano-int8/1.0.0"""
    kind, name = pid.split(".", 1)
    return Path("packages") / kind / name / ver


def human(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(n) < 1024:
            return f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TiB"


def sha256_of(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for block in iter(lambda: f.read(CHUNK), b""):
            h.update(block)
    return h.hexdigest()


def download(url: str, dest: Path, expect: int, retries: int = 3) -> bool:
    """带 Range 续传的下载。已完整则直接返回。"""
    dest.parent.mkdir(parents=True, exist_ok=True)
    for attempt in range(1, retries + 1):
        have = dest.stat().st_size if dest.exists() else 0
        if expect and have == expect:
            return True
        if expect and have > expect:
            dest.unlink()
            have = 0
        req = urllib.request.Request(url, headers={"User-Agent": "yileme-mirror/1"})
        if have:
            req.add_header("Range", f"bytes={have}-")
        t0 = time.time()
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                resumed = r.status == 206
                if not resumed:
                    have = 0
                total = expect or (int(r.headers.get("Content-Length") or 0) + have)
                mode = "ab" if resumed else "wb"
                last = 0.0
                with dest.open(mode) as f:
                    while True:
                        block = r.read(CHUNK)
                        if not block:
                            break
                        f.write(block)
                        have += len(block)
                        now = time.time()
                        if sys.stdout.isatty() and now - last > 0.5:
                            last = now
                            pct = (have * 100.0 / total) if total else 0
                            print(f"\r    {pct:5.1f}%  {human(have)} / {human(total)}",
                                  end="", flush=True)
            if sys.stdout.isatty():
                print("\r" + " " * 60 + "\r", end="")
            if expect and have != expect:
                raise IOError(f"size mismatch: got {have}, want {expect}")
            return True
        except Exception as e:  # noqa: BLE001
            if sys.stdout.isatty():
                print()
            print(f"    attempt {attempt}/{retries} failed: {type(e).__name__}: {e}")
            if attempt == retries:
                return False
            time.sleep(min(2 ** attempt, 8))
    return False


def cmd_fetch(args) -> int:
    staging: Path = args.staging
    ok = True
    for pid, pkg in PACKAGES.items():
        root = staging / repo_rel(pid, pkg["version"])
        print(f"\n== {pid}  → {root}")
        for i, (repo, src, dst, size, sha) in enumerate(pkg["files"], 1):
            target = root / dst
            label = f"[{i:2d}/{len(pkg['files'])}] {dst}"
            if target.exists() and target.stat().st_size == size:
                print(f"  {label}  已存在（{human(size)}）")
                continue
            url = f"{HF_BASE}/{repo}/resolve/main/{src}"
            print(f"  {label}  {human(size)}")
            if not download(url, target, size):
                print(f"  !! 下载失败：{dst}")
                ok = False
    return 0 if ok else 1


def cmd_verify(args) -> int:
    staging: Path = args.staging
    bad: list[str] = []
    computed: dict[str, str] = {}
    for pid, pkg in PACKAGES.items():
        root = staging / repo_rel(pid, pkg["version"])
        print(f"\n== {pid}")
        for repo, src, dst, size, sha in pkg["files"]:
            p = root / dst
            if not p.exists():
                print(f"  MISSING  {dst}")
                bad.append(f"{pid}/{dst}: missing")
                continue
            real = p.stat().st_size
            mark = "ok  "
            if real != size:
                mark = "SIZE"
                bad.append(f"{pid}/{dst}: size {real} != {size}")
            elif sha:
                got = sha256_of(p)
                computed[f"{pid}/{dst}"] = got
                if got != sha:
                    mark = "SHA "
                    bad.append(f"{pid}/{dst}: sha256 {got[:16]}… != {sha[:16]}…")
            else:
                got = sha256_of(p)
                computed[f"{pid}/{dst}"] = got
                mark = "ok* "
            print(f"  {mark} {dst}  {human(real)}")
    (args.staging / "_computed_sha.json").write_text(
        json.dumps(computed, indent=2), encoding="utf-8")
    print()
    if bad:
        print(f"校验失败 {len(bad)} 项：")
        for b in bad:
            print("  -", b)
        return 1
    print("全部通过。ok* = 上游无 LFS 哈希，已现算并记录。")
    return 0


def cmd_manifest(args) -> int:
    staging: Path = args.staging
    computed_path = staging / "_computed_sha.json"
    computed = json.loads(computed_path.read_text(encoding="utf-8")) if computed_path.exists() else {}
    rows = []
    for pid, pkg in PACKAGES.items():
        root = staging / repo_rel(pid, pkg["version"])
        files = []
        for repo, src, dst, size, sha in pkg["files"]:
            key = f"{pid}/{dst}"
            digest = sha or computed.get(key, "")
            if not digest:
                print(f"!! {key} 没有 sha256，先跑 verify")
                return 1
            files.append({"path": dst, "size": size, "sha256": digest})
        manifest = {"packageId": pid, "version": pkg["version"], "files": files}
        out = root / "manifest.json"
        out.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        total = sum(f["size"] for f in files)
        print(f"{pid}: {len(files)} 文件, {total:,} B = {total / 1048576:.1f} MiB → {out}")
        rows.append((pid, pkg, files, total))

    readme = ["# yileme-tts", "",
              "译了么 App 端侧 TTS 资源包。**权重来自上游开源模型，此处仅为镜像。**", "",
              "| 包 | 版本 | 文件数 | 字节 | MiB | 许可 | 上游 |",
              "|---|---|---:|---:|---:|---|---|"]
    for pid, pkg, files, total in rows:
        readme.append(f"| `{pid}` | {pkg['version']} | {len(files)} | {total:,} | "
                      f"{total / 1048576:.1f} | {pkg['license']} | {pkg['upstream']} |")
    readme += ["", "运行时引用：**commit sha**，不要 master（会前移）、不要 tag（可被移动）。",
               f"上传后跑 `python tool/check_index_pins.py` 把新提交号回填进内置 index，"
               f"并复核 {TAG} 之外的路径也已钉住。", "",
               "## 文件清单", ""]
    for pid, pkg, files, total in rows:
        readme += [f"### {pid}", "", "| 路径 | 字节 | SHA256 |", "|---|---:|---|"]
        readme += [f"| `{f['path']}` | {f['size']:,} | `{f['sha256']}` |" for f in files]
        readme.append("")
    (staging / "README.md").write_text("\n".join(readme), encoding="utf-8")
    print(f"README.md 已生成（{len(rows)} 个包）")
    return 0


def cmd_upload(args) -> int:
    staging: Path = args.staging
    manifests = list(staging.rglob("manifest.json"))
    if len(manifests) < len(PACKAGES):
        print(f"只有 {len(manifests)}/{len(PACKAGES)} 个 manifest.json，先跑 manifest")
        return 1

    base = ["modelscope", "upload", f"{MS_NAMESPACE}/{MS_REPO}"]
    steps: list[tuple[str, str]] = [(str(staging / "packages"), "packages")]
    for name in ("README.md", "LICENSE-APACHE-2.0.txt", "LICENSE-OpenRAIL-M.txt"):
        p = staging / name
        if p.exists():
            steps.append((str(p), name))
        else:
            print(f"警告：缺少 {name}（许可原文必须归档）")

    for local, dst in steps:
        # 位置参数必须在选项之前，否则 argparse 会把路径当成未知参数
        cmd = base + [local, dst, "--repo-type", "model",
                      "--commit-message", f"tts {TAG}: {dst}"]
        if args.revision:
            cmd += ["--revision", args.revision]
        print("$", " ".join(cmd))
        rc = subprocess.call(cmd)
        if rc != 0:
            print(f"!! 上传失败（{dst}），退出码 {rc}")
            return rc
    print("上传完成。接着跑 `probe` 验证直链。")
    return 0


def cmd_probe(args) -> int:
    rev = args.revision or TAG
    for pid, pkg in PACKAGES.items():
        rel = repo_rel(pid, pkg["version"])
        # 探一个真实权重 + manifest，验证 tag/路径/重定向都通
        targets = ["manifest.json", pkg["files"][0][2]]
        for t in targets:
            url = f"{MS_BASE}/{MS_NAMESPACE}/{MS_REPO}/resolve/{rev}/{rel.as_posix()}/{t}"
            req = urllib.request.Request(url, headers={"Range": "bytes=0-1023",
                                                       "User-Agent": "yileme-probe/1"})
            try:
                with urllib.request.urlopen(req, timeout=30) as r:
                    n = len(r.read())
                    print(f"  {r.status}  {n:4d} B  {pid}/{t}")
            except urllib.error.HTTPError as e:
                print(f"  {e.code}  {pid}/{t}  ← 失败")
                return 1
            except Exception as e:  # noqa: BLE001
                print(f"  ERR  {pid}/{t}  {e}")
                return 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["fetch", "verify", "manifest", "upload", "probe"])
    ap.add_argument("--staging", type=Path, default=DEFAULT_STAGING)
    ap.add_argument("--revision", default="", help="upload/probe 用的 tag")
    args = ap.parse_args()
    args.staging = args.staging.resolve()
    print(f"staging: {args.staging}")
    return {"fetch": cmd_fetch, "verify": cmd_verify, "manifest": cmd_manifest,
            "upload": cmd_upload, "probe": cmd_probe}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
