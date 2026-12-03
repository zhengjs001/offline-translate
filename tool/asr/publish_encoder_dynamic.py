"""把动态长度 encoder 发布到魔搭资源仓库，并同步更新该包的 manifest.json。

背景：App 端 `onnx_asr_engine.dart` 启动时探测 `asr_encoder_dyn_int8.onnx` 是否存在，
存在就走可变长度路径（mel 只算到实际音频长度），否则回退到固定 30 秒的
`asr_encoder_fixed_int8.onnx`。模型文件必须先上仓库，端侧的能力才会被激活。

流程（幂等，可重复跑）：
  1. 算本地文件的 size / sha256
  2. 与远端 manifest 比对，缺则上传文件
  3. 把新条目并入 manifest 后上传 manifest（保持原文件顺序，新条目追加在末尾）
  4. 回读远端 manifest 校验条目真的生效

用法：
  python tool/asr/publish_encoder_dynamic.py            # 发布 int8 版
  python tool/asr/publish_encoder_dynamic.py --dry-run  # 只算哈希、打印计划
  python tool/asr/publish_encoder_dynamic.py --skip-upload-missing  # 只更新 manifest

凭证：MODELSCOPE_API_TOKEN，脚本会按以下顺序取
  1) 已有环境变量  2) ~/.config/modelscope.env
"""
import argparse
import hashlib
import json
import os
import sys

MODEL_DIR = r"D:/AI/models/qwen3-asr-0.6b"
REPO_ID = "zhengjs008/yileme-pkgs"
REVISION = "master"
PKG_DIR = "packages/asr/qwen3-asr-0.6b-int8/1.0.0"
LOCAL_NAME = "asr_encoder_dyn_int8.onnx"
REMOTE_NAME = "asr_encoder_dyn_int8.onnx"
MANIFEST_NAME = "manifest.json"


def ensure_token():
    if os.environ.get("MODELSCOPE_API_TOKEN"):
        return
    for p in (
        os.path.expanduser("~/.config/modelscope.env"),
        os.path.expanduser("~/.modelscope/env"),
    ):
        if not os.path.exists(p):
            continue
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            if k.strip() == "MODELSCOPE_API_TOKEN":
                os.environ["MODELSCOPE_API_TOKEN"] = v.strip().strip('"').strip("'")
                print(f"[auth] 从 {p} 载入 MODELSCOPE_API_TOKEN")
                return
    raise SystemExit("[FAIL] 找不到 MODELSCOPE_API_TOKEN（环境变量或 ~/.config/modelscope.env）")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 * 1024 * 1024)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--skip-upload-missing", action="store_true")
    args = ap.parse_args()

    local = os.path.join(MODEL_DIR, LOCAL_NAME)
    if not os.path.exists(local):
        raise SystemExit(f"[FAIL] 本地文件不存在: {local}")

    size = os.path.getsize(local)
    print(f"[1/4] 计算哈希 {LOCAL_NAME} ({size / 2**20:.1f} MiB) …")
    digest = sha256(local)
    print(f"      size={size} sha256={digest}")

    ensure_token()
    from modelscope.hub.api import HubApi

    api = HubApi()
    mf_remote_path = f"{PKG_DIR}/{MANIFEST_NAME}"

    print(f"[2/4] 读取远端 manifest …")
    # 仓库是公开读的，manifest 直接走 resolve 下载，比 SDK 的下载接口轻。
    import urllib.request

    mf_url = f"https://modelscope.cn/models/{REPO_ID}/resolve/{REVISION}/{mf_remote_path}"
    with urllib.request.urlopen(mf_url, timeout=60) as r:
        mf = json.loads(r.read().decode("utf-8"))
    paths = [f["path"] for f in mf["files"]]
    print(f"      远端现有 {len(paths)} 个文件；已含动态 encoder: {REMOTE_NAME in paths}")

    entry = {"path": REMOTE_NAME, "size": size, "sha256": digest}

    if REMOTE_NAME not in paths:
        if args.skip_upload_missing:
            raise SystemExit("[FAIL] 远端缺文件且指定了 --skip-upload-missing")
        if args.dry_run:
            print(f"      [dry-run] 将上传 {LOCAL_NAME} → {PKG_DIR}/{REMOTE_NAME}")
        else:
            print(f"[3/4] 上传 {LOCAL_NAME} → {REPO_ID}/{PKG_DIR}/{REMOTE_NAME} …")
            api.upload_file(
                repo_id=REPO_ID,
                path_or_fileobj=local,
                path_in_repo=f"{PKG_DIR}/{REMOTE_NAME}",
                revision=REVISION,
                commit_message=f"asr: add dynamic-length encoder {REMOTE_NAME}",
            )
            print("      上传完成")
        mf["files"].append(entry)
    else:
        old = next(f for f in mf["files"] if f["path"] == REMOTE_NAME)
        if old.get("sha256") != digest or old.get("size") != size:
            raise SystemExit(
                f"[FAIL] 远端已有同名但内容不同，拒绝覆盖：\n  remote={old}\n  local={entry}"
            )
        print("[3/4] 远端已存在且哈希一致，跳过上传")

    body = json.dumps(mf, ensure_ascii=False, indent=2) + "\n"
    out_mf = os.path.join(MODEL_DIR, "app_manifest.json")
    with open(out_mf, "w", encoding="utf-8") as f:
        f.write(body)
    total = sum(x["size"] for x in mf["files"])
    print(f"      新 manifest: {len(mf['files'])} 个文件，合计 {total / 2**20:.0f} MiB")

    if args.dry_run:
        print(f"[4/4] [dry-run] 将上传 manifest → {mf_remote_path}")
        print("\n--- manifest 预览 ---")
        print(body)
        return

    print(f"[4/4] 上传 manifest → {mf_remote_path} …")
    api.upload_file(
        repo_id=REPO_ID,
        path_or_fileobj=out_mf,
        path_in_repo=mf_remote_path,
        revision=REVISION,
        commit_message="asr: manifest 追加动态长度 encoder",
    )

    # 回读校验
    import urllib.request

    url = f"https://modelscope.cn/models/{REPO_ID}/resolve/{REVISION}/{mf_remote_path}"
    with urllib.request.urlopen(url, timeout=60) as r:
        got = json.loads(r.read().decode("utf-8"))
    names = [f["path"] for f in got["files"]]
    ok_names = [n for n in (REMOTE_NAME,) if n in names]
    print(f"      远端回读: {len(names)} 个文件；动态 encoder {'✅ 已生效' if ok_names else '❌ 缺失'}")
    if not ok_names:
        raise SystemExit("[FAIL] 回读未发现动态 encoder")
    print("\n[OK] 发布完成。端侧下次拉取资源包时会自动补下新增文件。")


if __name__ == "__main__":
    main()
