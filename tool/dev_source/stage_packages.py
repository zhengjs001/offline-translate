"""按备份工程权威 manifest 逐文件校验本地产物，通过后 stage 成 App 分发目录。

数据源（只读，不修改）：
  release/manifest/<name>.json  —— 每个文件的 size + sha256（权威）
  release/manifest/sources.json —— 包 key 到本地目录 + 文件名映射

用法：
  python tool/dev_source/stage_packages.py <package-key> [<package-key> ...]
  package-key 形如 asr.qwen3-asr-0.6b|int8

输出：
  tool/dev_source/real/<kind>/<slug>-<variant>/1.0.0/
    - 校验通过的文件（原样复制，字节不变）
    - manifest.json（App 用简版：packageId/version/files[path,size,sha256]）
"""
import hashlib
import json
import os
import shutil
import sys

BAK = r"D:\AI\project\lixianFy APP_Bak\release\manifest"
STAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real")

MANIFESTS = {
    "asr.qwen3-asr-0.6b|int8": "qwen3-asr-0.6b-int8-v1.0.0.json",
    "mt.qwen3-0.6b|int8": "qwen3-0.6b-int8-v1.0.0.json",
    "mt.qwen3-0.6b|int8g": "qwen3-0.6b-int8g-v1.0.0.json",
}

SLUG_DIR = {
    "asr.qwen3-asr-0.6b|int8": ("asr", "qwen3-asr-0.6b-int8"),
    "mt.qwen3-0.6b|int8": ("mt", "qwen3-0.6b-int8"),
    "mt.qwen3-0.6b|int8g": ("mt", "qwen3-0.6b-int8g"),
}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 * 1024 * 1024)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def stage(key):
    mf_name = MANIFESTS[key]
    src = json.load(open(os.path.join(BAK, mf_name), encoding="utf-8"))
    sources = json.load(open(os.path.join(BAK, "sources.json"), encoding="utf-8"))
    src_dir = sources["packages"][key]["dir"]
    fmap = sources["packages"][key]["map"]

    kind, slug = SLUG_DIR[key]
    out_dir = os.path.join(STAGE, kind, slug, "1.0.0")
    os.makedirs(out_dir, exist_ok=True)

    print(f"\n=== {key} ===")
    print(f"源目录: {src_dir}")
    print(f"输出:   {out_dir}")

    files_out = []
    total = 0
    for spec in src["files"]:
        rel = spec["path"]
        local_name = fmap.get(rel, rel)
        local_path = os.path.join(src_dir, local_name)
        want_size = spec["size"]
        want_sha = spec["sha256"].lower()

        if not os.path.exists(local_path):
            raise SystemExit(f"[FAIL] 缺文件: {local_path}")
        got_size = os.path.getsize(local_path)
        if got_size != want_size:
            raise SystemExit(f"[FAIL] 体积不符 {rel}: {got_size} != {want_size}")
        got_sha = sha256(local_path)
        if got_sha != want_sha:
            raise SystemExit(f"[FAIL] SHA 不符 {rel}: {got_sha} != {want_sha}")

        dst = os.path.join(out_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copyfile(local_path, dst)
        assert os.path.getsize(dst) == want_size and sha256(dst) == want_sha

        files_out.append({"path": rel, "size": want_size, "sha256": want_sha})
        total += want_size
        print(f"  OK {rel}  {want_size} B  {want_sha[:12]}")

    if total != src["totalBytes"]:
        raise SystemExit(f"[FAIL] 合计不符: {total} != {src['totalBytes']}")
    if total != sum(f["size"] for f in files_out):
        raise SystemExit("[FAIL] manifest 合计不符")

    app_mf = {
        "packageId": src["id"],
        "version": src["version"],
        "files": files_out,
    }
    with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(app_mf, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print(f"  ✓ 全部 {len(files_out)} 文件校验通过，合计 {total} B，manifest 已生成")


if __name__ == "__main__":
    keys = sys.argv[1:] or list(MANIFESTS)
    for k in keys:
        if k not in MANIFESTS:
            raise SystemExit(f"未知 package-key: {k}")
    for k in keys:
        stage(k)
