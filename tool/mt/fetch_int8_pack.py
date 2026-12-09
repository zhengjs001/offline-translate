#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把在架的 int8g 包下到本地，作为反量化的源头。

校验必须按**远端 manifest 里记的 sha256** 比，不能拿下载完的文件自己算一遍就当
校验过 —— 那样只能发现传输截断，发现不了内容不对。

用法：python3 tool/mt/fetch_int8_pack.py --out /tmp/q4src
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import urllib.request

REPO_ID = "zhengjs008/yileme-pkgs"
REVISION = "master"
PKG_DIR = "packages/mt/qwen3-0.6b-int8g/1.0.0"
WANT = [
    "model_int8.onnx",
    "model_int8.onnx.data",
    "tokenizer.json",
    "config.json",
    "chat_template.jinja",
]


def load_token() -> str:
    tok = os.environ.get("MODELSCOPE_API_TOKEN")
    if tok:
        return tok
    for p in (os.path.expanduser("~/.config/modelscope.env"),
              os.path.expanduser("~/.modelscope/env")):
        if not os.path.exists(p):
            continue
        for line in open(p, encoding="utf-8"):
            if line.strip().startswith("MODELSCOPE_API_TOKEN="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    raise SystemExit("[FAIL] 找不到 MODELSCOPE_API_TOKEN")


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def get(url: str, tok: str) -> bytes:
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="/tmp/q4src")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    tok = load_token()
    base = f"https://www.modelscope.cn/models/{REPO_ID}/resolve/{REVISION}/{PKG_DIR}"

    mf = json.loads(get(base + "/manifest.json", tok))
    want = {f["path"]: f for f in mf["files"] if f["path"] in WANT}
    for name in WANT:
        if name not in want:
            raise SystemExit(f"[FAIL] manifest 里没有 {name}")

    for name in WANT:
        dst = os.path.join(args.out, name)
        meta = want[name]
        if os.path.exists(dst) and os.path.getsize(dst) == meta["size"] \
                and sha256(dst) == meta["sha256"]:
            print(f"  已存在且校验通过: {name}")
            continue
        print(f"  下载 {name} ({meta['size']/2**20:.1f} MiB) …", flush=True)
        with open(dst, "wb") as f:
            f.write(get(f"{base}/{name}", tok))
        if os.path.getsize(dst) != meta["size"] or sha256(dst) != meta["sha256"]:
            raise SystemExit(f"[FAIL] {name} 校验不一致")
    print(f"完成 → {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
