"""把 kokoro + supertonic 合成一个 tts.all 包：压 xz、按串行顺序出 manifest。"""
import hashlib
import json
import lzma
import os
import shutil
import sys
from concurrent.futures import ProcessPoolExecutor

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "src")
OUT = os.path.join(ROOT, "bundle")
PKG_ID = "tts.all"
VERSION = "2.0.0"
PRESET = 6

# 下载顺序 = 用户等待顺序：中文三件套先到位，多语种大图在后。
# 多语种内部也从小到大 —— 中断后重试时，续传粒度是单文件。
PLAN = [
    ("kokoro", "model.onnx.xz", "model.onnx.xz", False),
    ("kokoro", "zh_g2p.json.xz", "zh_g2p.json.xz", False),
    ("kokoro", "voice.npy", "voice.npy", False),
    ("supertonic", "onnx/duration_predictor.onnx", "onnx/duration_predictor.onnx", True),
    ("supertonic", "onnx/text_encoder.onnx", "onnx/text_encoder.onnx", True),
    ("supertonic", "onnx/tts.json", "onnx/tts.json", False),
    ("supertonic", "onnx/unicode_indexer.json", "onnx/unicode_indexer.json", False),
    ("supertonic", "onnx/vocoder.onnx", "onnx/vocoder.onnx", True),
    ("supertonic", "onnx/vector_estimator.onnx", "onnx/vector_estimator.onnx", True),
] + [
    ("supertonic", f"voice_styles/{v}.json", f"voice_styles/{v}.json", False)
    for v in ("F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5")
]


def xz_one(job):
    src_rel, dst_rel = job
    src = os.path.join(SRC, src_rel)
    dst = os.path.join(OUT, dst_rel + ".xz")
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if os.path.exists(dst) and os.path.getmtime(dst) >= os.path.getmtime(src):
        return dst, os.path.getsize(dst), "skip"
    comp = lzma.LZMACompressor(format=lzma.FORMAT_XZ, preset=PRESET)
    tmp = dst + ".part"
    with open(src, "rb") as fi, open(tmp, "wb") as fo:
        while True:
            chunk = fi.read(1 << 22)
            if not chunk:
                break
            fo.write(comp.compress(chunk))
        fo.write(comp.flush())
    os.replace(tmp, dst)
    return dst, os.path.getsize(dst), "ok"


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    if os.path.isdir(OUT):
        shutil.rmtree(OUT)
    os.makedirs(OUT, exist_ok=True)

    to_xz = []
    for src_dir, rel, out_rel, do_xz in PLAN:
        job = (f"{src_dir}/{rel}", out_rel)
        if do_xz:
            to_xz.append(job)
            continue
        dst = os.path.join(OUT, out_rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(os.path.join(SRC, src_dir, rel), dst)
        print(f"copy {out_rel} {os.path.getsize(dst) / 1e6:.1f} MB", flush=True)

    with ProcessPoolExecutor(max_workers=2) as ex:
        for dst, size, st in ex.map(xz_one, to_xz):
            rel = os.path.relpath(dst, OUT).replace(os.sep, "/")
            print(f"xz   {rel} {size / 1e6:.1f} MB ({st})", flush=True)

    files = []
    total = 0
    for src_dir, rel, out_rel, do_xz in PLAN:
        final_rel = out_rel + ".xz" if do_xz else out_rel
        p = os.path.join(OUT, final_rel)
        size = os.path.getsize(p)
        total += size
        files.append({"path": final_rel, "size": size, "sha256": sha256_of(p)})

    manifest = {"packageId": PKG_ID, "version": VERSION, "files": files}
    with open(os.path.join(ROOT, "manifest-tts.all.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)

    print(f"\ntotal {total} bytes = {total / 1e6:.1f} MB ({total / (1 << 20):.1f} MiB)")
    print(f"files {len(files)}")


if __name__ == "__main__":
    sys.exit(main())
