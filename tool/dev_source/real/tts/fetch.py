"""把两个 TTS 源包从魔搭拉下来，落到 tool/dev_source/real/tts/src/。"""
import hashlib
import json
import os
import subprocess
import sys

BASE = "https://modelscope.cn/models/zhengjs008/yileme-tts/resolve"
ROOT = os.path.dirname(os.path.abspath(__file__))
JOBS = [
    ("kokoro", "tts-v1.3.0/packages/tts/tts.kokoro-zh/1.0.1"),
    ("supertonic", "tts-v1.0.0/packages/tts/supertonic-3/1.0.0"),
]


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    total_miss = 0
    for name, prefix in JOBS:
        manifest = json.load(open(os.path.join(ROOT, name, "manifest.json"), encoding="utf-8"))
        for f in manifest["files"]:
            dst = os.path.join(ROOT, "src", name, f["path"])
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.exists(dst) and os.path.getsize(dst) == f["size"]:
                if sha256_of(dst) == f["sha256"]:
                    print(f"skip {name}/{f['path']}", flush=True)
                    continue
            url = f"{BASE}/{prefix}/{f['path']}"
            print(f"get  {name}/{f['path']} ({f['size'] / 1e6:.1f} MB)", flush=True)
            tmp = dst + ".part"
            r = subprocess.run(
                ["curl", "-sL", "--retry", "3", "--retry-delay", "2", "--max-time", "1800",
                 "-o", tmp, "-w", "%{http_code}", url],
                capture_output=True, text=True,
            )
            code = (r.stdout or "").strip()
            if code != "200" or not os.path.exists(tmp):
                print(f"  FAIL http={code} {r.stderr[:200]}", flush=True)
                total_miss += 1
                continue
            got = os.path.getsize(tmp)
            if got != f["size"]:
                print(f"  SIZE MISMATCH got={got} want={f['size']}", flush=True)
                total_miss += 1
                continue
            digest = sha256_of(tmp)
            if digest != f["sha256"]:
                print(f"  SHA MISMATCH got={digest[:16]} want={f['sha256'][:16]}", flush=True)
                total_miss += 1
                continue
            os.replace(tmp, dst)
            print("  ok", flush=True)
    print("DONE missing=", total_miss, flush=True)
    return 1 if total_miss else 0


if __name__ == "__main__":
    sys.exit(main())
