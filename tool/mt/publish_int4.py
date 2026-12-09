#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 int4 版的 MT 包发布到魔搭，并生成 manifest。

与 `tool/asr/publish_encoder_dynamic.py` 同一套做法（算哈希 → 传文件 → 传
manifest → 回读校验），差别只是这次是一个**全新目录**，五个文件都要传。

先传权重再传 manifest：manifest 是 App 端判断「包齐了」的唯一依据，它先到
会让用户看到一个下不全的包。

用法：
  python3 publish_int4.py --dry-run
  python3 publish_int4.py
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import urllib.request

REPO_ID = "zhengjs008/yileme-pkgs"
REVISION = "master"
PKG_DIR = "packages/mt/qwen3-0.6b-int4/1.0.0"
SRC = "/tmp/q4/pkg"
FILES = [
    "model_int4.onnx",
    "model_int4.onnx.data",
    "tokenizer.json",
    "config.json",
    "chat_template.jinja",
]
MANIFEST = "manifest.json"


def ensure_token() -> None:
    if os.environ.get("MODELSCOPE_API_TOKEN"):
        return
    for p in (os.path.expanduser("~/.config/modelscope.env"),
              os.path.expanduser("~/.modelscope/env")):
        if not os.path.exists(p):
            continue
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if line.startswith("MODELSCOPE_API_TOKEN="):
                os.environ["MODELSCOPE_API_TOKEN"] = line.split("=", 1)[1].strip().strip('"').strip("'")
                print(f"[auth] 载入 {p}")
                return
    raise SystemExit("[FAIL] 找不到 MODELSCOPE_API_TOKEN")


TEXT_SUFFIXES = (".json", ".jinja", ".txt")


def normalize_newlines(path: str) -> None:
    """把 CRLF 归一成 LF（原地改写）。

    踩过的坑（2026-12-09 实机卡 99%）：Windows 上生成的 config.json /
    chat_template.jinja 是 CRLF，本地按 CRLF 算的 size/sha256 进了 manifest，
    而 ModelScope 存的是 LF 版本 —— 客户端每轮校验都判「大小不符」，删掉重下，
    进度永远停在 99%，界面上还只是「不动了」。归一后再算哈希，清单才和服务端
    真正的字节一致。
    """
    if not path.endswith(TEXT_SUFFIXES):
        return
    with open(path, "rb") as f:
        raw = f.read()
    if b"\r\n" not in raw:
        return
    fixed = raw.replace(b"\r\n", b"\n")
    with open(path, "wb") as f:
        f.write(fixed)
    print(f"      [normalize] {os.path.basename(path)} CRLF→LF "
          f"{len(raw)}→{len(fixed)} B")


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 * 1024 * 1024)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def main() -> int:
    global SRC
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC, help="含 5 个文件的本地目录")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    SRC = args.src

    print("[1/4] 计算哈希")
    entries = []
    for name in FILES:
        p = os.path.join(SRC, name)
        if not os.path.exists(p):
            raise SystemExit(f"[FAIL] 缺文件 {p}")
        normalize_newlines(p)
        size = os.path.getsize(p)
        entries.append({"path": name, "size": size, "sha256": sha256(p)})
        print(f"      {name:28s} {size/2**20:8.1f} MiB  {entries[-1]['sha256'][:16]}…")

    mf = {
        "packageId": "mt.qwen3-0.6b",
        "version": "1.0.0",
        "files": entries,
    }
    body = json.dumps(mf, ensure_ascii=False, indent=2) + "\n"
    mf_path = os.path.join(SRC, MANIFEST)
    with open(mf_path, "w", encoding="utf-8") as f:
        f.write(body)
    total = sum(e["size"] for e in entries)
    print(f"      manifest: {len(entries)} 个文件，合计 {total/2**20:.0f} MiB")

    if args.dry_run:
        print("\n--- manifest ---\n" + body)
        return 0

    ensure_token()
    from modelscope.hub.api import HubApi

    api = HubApi(token=os.environ["MODELSCOPE_API_TOKEN"])
    print(f"[2/4] 上传 {len(FILES)} 个文件 → {REPO_ID}/{PKG_DIR}")
    for name in FILES:
        print(f"      {name} …", flush=True)
        api.upload_file(
            repo_id=REPO_ID,
            path_or_fileobj=os.path.join(SRC, name),
            path_in_repo=f"{PKG_DIR}/{name}",
            revision=REVISION,
            commit_message=f"mt: add qwen3-0.6b int4 ({name})",
        )
    print("[3/4] 上传 manifest")
    api.upload_file(
        repo_id=REPO_ID,
        path_or_fileobj=mf_path,
        path_in_repo=f"{PKG_DIR}/{MANIFEST}",
        revision=REVISION,
        commit_message="mt: manifest for int4 variant",
    )

    print("[4/4] 回读校验")
    url = f"https://modelscope.cn/models/{REPO_ID}/resolve/{REVISION}/{PKG_DIR}/{MANIFEST}"
    with urllib.request.urlopen(url, timeout=60) as r:
        got = json.loads(r.read().decode("utf-8"))
    names = {f["path"]: f["sha256"] for f in got["files"]}
    bad = [e["path"] for e in entries if names.get(e["path"]) != e["sha256"]]
    if bad:
        raise SystemExit(f"[FAIL] 回读哈希不一致: {bad}")
    print(f"      远端 {len(names)} 个文件，哈希全部一致 ✅")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
