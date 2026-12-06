#!/usr/bin/env python3
"""从 git tag 打 SDK 交付 zip，并附 SHA256 清单。

为什么从 tag 出而不是拷目录：交付件必须**可复现**。拷目录会把 `build/`、
`.dart_tool/`、编辑器临时文件一起带走，而且没人能证明客户手里那包对应哪次提交。
从 tag 打则天然一致 —— 同一 tag 打十次，字节完全相同（zipfile 写入时间戳固定）。

用法：

    python tool/pack_sdk.py                    # 用默认 tag sdk-v1.0.0
    python tool/pack_sdk.py --tag sdk-v1.1.0
    python tool/pack_sdk.py --tag sdk-v1.0.0 --out dist/

产物：

    dist/kunjingai_offline_translate-<ver>.zip
      ├── README.md                  # 三步接入（客户先看这个）
      ├── SHA256SUMS.txt             # 逐文件哈希，`sha256sum -c` 可直接验
      ├── pubspec.yaml / lib / android / assets ...
      └── example/                   # 空壳集成工程（零配置证据，不是可跑产物）

排除规则不用手写：`git ls-tree` 只包含入库文件，`build/` 与 `.dart_tool/`
本来就在 .gitignore 里。
"""
from __future__ import annotations

import argparse
import hashlib
import io
import re
import subprocess
import sys
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent          # flutter_app
PKG_REL = "packages/kunjingai_offline_translate"
DEFAULT_TAG = "sdk-v1.0.0"
FIXED_TIME = (2026, 1, 1, 0, 0, 0)                          # 固定时间戳 → 字节可复现


def _git(*args: str) -> bytes:
    p = subprocess.run(["git", *args], cwd=REPO_ROOT, capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} 失败：{p.stderr.decode(errors='replace').strip()}")
    return p.stdout


def _resolve_tag(tag: str) -> str:
    """校验 tag 存在，返回 commit sha。不存在时给出可操作的提示。"""
    try:
        return _git("rev-parse", "--verify", f"{tag}^{{commit}}").decode().strip()
    except RuntimeError:
        tags = _git("tag", "-l", "sdk-v*").decode().split()
        hint = f"现有 tag：{', '.join(tags)}" if tags else "还没有任何 sdk-v* tag"
        raise SystemExit(
            f"tag {tag} 不存在（{hint}）。\n"
            f"先提交全部改动再打 tag：\n"
            f"  git tag -a {tag} -m '{tag}：首个对外交付版'\n"
            f"  git push origin {tag}"
        )


def _pkg_version(commit: str) -> str:
    """从 tag 里的 pubspec.yaml 读 version，交叉校验 Dart 常量。"""
    pub = _git("cat-file", "blob", f"{commit}:{PKG_REL}/pubspec.yaml").decode()
    m = re.search(r"^version:\s*(\S+)", pub, re.M)
    if not m:
        raise SystemExit("pubspec.yaml 里没有 version")
    ver = m.group(1)
    kit = _git("cat-file", "blob",
               f"{commit}:{PKG_REL}/lib/src/api/kunjingai_translate_kit.dart").decode()
    m2 = re.search(r"static const String version = '([^']+)'", kit)
    if not m2:
        raise SystemExit("kunjingai_translate_kit.dart 里找不到 version 常量")
    if m2.group(1) != ver:
        raise SystemExit(
            f"版本不一致：pubspec={ver}，Kit.version={m2.group(1)}。\n"
            f"（test/sdk_version_test.dart 也会拦这条，先修再打 tag）"
        )
    return ver


def _entries(commit: str) -> list[tuple[str, bytes]]:
    """tag 下该包的全部入库文件（按路径排序，保证可复现）。"""
    out = []
    listing = _git("ls-tree", "-r", "--name-only", commit, "--", PKG_REL).decode()
    for path in sorted(p.strip() for p in listing.splitlines() if p.strip()):
        rel = path[len(PKG_REL) + 1:]
        out.append((rel, _git("cat-file", "blob", f"{commit}:{path}")))
    return out


def _sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def pack(tag: str, out_dir: Path) -> int:
    commit = _resolve_tag(tag)
    ver = _pkg_version(commit)
    entries = _entries(commit)
    if not entries:
        raise SystemExit(f"{tag} 下 {PKG_REL} 是空的 —— tag 打错位置了？")

    sums = io.StringIO()
    for rel, blob in entries:
        sums.write(f"{_sha(blob)}  {rel}\n")
    sums_bytes = sums.getvalue().encode()

    root = f"kunjingai_offline_translate-{ver}"
    out_dir.mkdir(parents=True, exist_ok=True)
    dst = out_dir / f"{root}.zip"

    with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        def put(name: str, data: bytes) -> None:
            info = zipfile.ZipInfo(f"{root}/{name}", date_time=FIXED_TIME)
            info.external_attr = 0o644 << 16
            z.writestr(info, data)

        for rel, blob in entries:
            put(rel, blob)
        put("SHA256SUMS.txt", sums_bytes)

    size = dst.stat().st_size
    print(f"tag      {tag} → {commit[:12]}")
    print(f"SDK 版本 {ver}")
    print(f"文件     {len(entries)} 个（+SHA256SUMS.txt）")
    print(f"产物     {dst}")
    print(f"大小     {size / 1048576:.2f} MB")
    print(f"zip SHA256 {_sha(dst.read_bytes())}")
    print("\n客户侧校验：")
    print(f"  unzip {dst.name} && cd {root} && sha256sum -c SHA256SUMS.txt")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tag", default=DEFAULT_TAG, help=f"出包用的 git tag（默认 {DEFAULT_TAG}）")
    ap.add_argument("--out", type=Path, default=REPO_ROOT / "dist", help="产物目录（默认 flutter_app/dist）")
    a = ap.parse_args()
    return pack(a.tag, a.out.resolve())


if __name__ == "__main__":
    sys.exit(main())
