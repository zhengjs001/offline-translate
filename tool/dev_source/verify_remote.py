"""从魔搭仓库重新下载每个包，逐文件校验 size + SHA256（端到端验收）。

用法：python tool/dev_source/verify_remote.py
校验对象：tool/dev_source/real 下每个包的 manifest.json
远端基址：https://modelscope.cn/models/zhengjs008/yileme-pkgs/resolve/master/
"""
import hashlib
import json
import os
import urllib.request

STAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real")
BASE = "https://modelscope.cn/models/zhengjs008/yileme-pkgs/resolve/master/"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 * 1024 * 1024)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def fetch(url, dst):
    parent = os.path.dirname(dst)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with urllib.request.urlopen(url, timeout=120) as r, open(dst, "wb") as f:
        while True:
            b = r.read(8 * 1024 * 1024)
            if not b:
                break
            f.write(b)


def verify_pkg(out_dir, remote_dir):
    mf = json.load(open(os.path.join(out_dir, "manifest.json"), encoding="utf-8"))
    print(f"\n=== {mf['packageId']} / {mf['version']} ({remote_dir}) ===")
    total = 0
    for spec in mf["files"]:
        rel = spec["path"]
        dst = os.path.join(out_dir, "_verify", rel)
        fetch(BASE + remote_dir + "/" + rel, dst)
        got_size = os.path.getsize(dst)
        got_sha = sha256(dst)
        ok = got_size == spec["size"] and got_sha == spec["sha256"].lower()
        print(f"  {'OK' if ok else 'FAIL'} {rel}  {got_size} B  {got_sha[:12]}")
        if not ok:
            raise SystemExit(f"[FAIL] 远端文件不符: {rel}")
        total += got_size
        os.remove(dst)
    print(f"  ✓ 全部 {len(mf['files'])} 文件远端校验通过，合计 {total} B")


if __name__ == "__main__":
    verify_pkg(os.path.join(STAGE, "asr", "qwen3-asr-0.6b-int8", "1.0.0"),
               "packages/asr/qwen3-asr-0.6b-int8/1.0.0")
    verify_pkg(os.path.join(STAGE, "mt", "qwen3-0.6b-int8", "1.0.0"),
               "packages/mt/qwen3-0.6b-int8/1.0.0")
    verify_pkg(os.path.join(STAGE, "mt", "qwen3-0.6b-int8g", "1.0.0"),
               "packages/mt/qwen3-0.6b-int8g/1.0.0")
    verify_pkg(os.path.join(STAGE, "tts", "kokoro-82m-fp32", "1.0.0"),
               "packages/tts/kokoro-82m-fp32/1.0.0")
