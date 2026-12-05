"""打 Kokoro 中文语音包：模型与音素表都走 xz，音色向量保持原样。

为什么压：int8 权重熵不高，xz 能省 13~14% 下载量（91.16 MB → 78.2 MB）。
解压发生在端侧第一次用到模型时（`PackageUnpacker`），解完即删压缩包，
所以磁盘占用不变。音素表 2 MB 压完只剩几百 KB，一起压。

用法：
    python tool/tts/pack_tts_pkg.py \
        --id tts.kokoro-zh --version 1.0.0 \
        --model .../model.onnx --g2p .../zh_g2p.json --voice .../zf_xiaoxiao.npy \
        --out ../../.mirror_staging

产物：
    <out>/packages/tts/<id>/<version>/{model.onnx.xz,zh_g2p.json.xz,voice.npy,manifest.json}
"""

import argparse
import hashlib
import json
import lzma
import os
import shutil
import sys
import time


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def xz_file(src: str, dst: str, preset: int) -> tuple[int, int]:
    """压缩成 xz（FORMAT_XZ）。返回 (原始字节, 压缩字节)。"""
    t0 = time.perf_counter()
    raw = open(src, "rb").read()
    comp = lzma.compress(raw, format=lzma.FORMAT_XZ, preset=preset)
    with open(dst, "wb") as f:
        f.write(comp)
    print(f"  {os.path.basename(dst):22} {len(raw)/1e6:7.2f} -> {len(comp)/1e6:7.2f} MB "
          f"({len(comp)*100/len(raw):5.1f}%)  {time.perf_counter()-t0:.0f}s")
    return len(raw), len(comp)


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--id", required=True, help="包 id，如 tts.kokoro-zh")
    p.add_argument("--version", required=True)
    p.add_argument("--model", required=True, help="fp32/int8 onnx")
    p.add_argument("--g2p", required=True, help="zh_g2p.json")
    p.add_argument("--voice", required=True, help="音色向量 .npy")
    p.add_argument("--out", required=True, help="仓库根（会写 packages/<kind>/<id>/<ver>/）")
    p.add_argument("--preset", type=int, default=9, help="xz 预设 0-9，默认 9")
    p.add_argument("--no-xz", action="store_true", help="不压缩（对照用）")
    args = p.parse_args()

    kind = args.id.split(".")[0]                      # tts.kokoro-zh -> tts
    dst_dir = os.path.join(args.out, "packages", kind, args.id, args.version)
    if os.path.isdir(dst_dir):
        shutil.rmtree(dst_dir)
    os.makedirs(dst_dir, exist_ok=True)

    print(f"打包 {args.id} {args.version} -> {dst_dir}")
    files = []

    def emit(src: str, name: str, compress: bool):
        out_name = name + (".xz" if compress else "")
        dst = os.path.join(dst_dir, out_name)
        if compress:
            xz_file(src, dst, args.preset)
        else:
            shutil.copyfile(src, dst)
            print(f"  {out_name:22} {os.path.getsize(dst)/1e6:7.2f} MB (未压缩)")
        files.append({
            "path": out_name,
            "size": os.path.getsize(dst),
            "sha256": sha256_of(dst),
        })

    emit(args.model, "model.onnx", not args.no_xz)
    emit(args.g2p, "zh_g2p.json", not args.no_xz)
    emit(args.voice, "voice.npy", False)

    manifest = {
        "packageId": args.id,
        "version": args.version,
        "files": files,
    }
    mpath = os.path.join(dst_dir, "manifest.json")
    with open(mpath, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
        f.write("\n")

    total = sum(x["size"] for x in files)
    print(f"\nmanifest 已写 {mpath}")
    print(f"包总计 {total:,} B = {total/1e6:.2f} MB")
    print("\nstable.json 片段：")
    print(json.dumps({
        "totalBytes": total,
        "manifest": f"packages/{kind}/{args.id}/{args.version}/manifest.json",
    }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
