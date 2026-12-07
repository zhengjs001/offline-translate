#!/usr/bin/env python3
"""从 git tag 打 SDK 交付 zip，并附 SHA256 清单。

为什么从 tag 出而不是拷目录：交付件必须**可复现**。拷目录会把 `build/`、
`.dart_tool/`、编辑器临时文件一起带走，而且没人能证明客户手里那包对应哪次提交。
从 tag 打则天然一致 —— 同一 tag 打十次，字节完全相同（zipfile 写入时间戳固定）。

用法：

    python tool/pack_sdk.py                    # 默认 tag sdk-v1.0.0，落到「产品需求/SDK交付/」
    python tool/pack_sdk.py --tag sdk-v1.1.0
    python tool/pack_sdk.py --tag sdk-v1.0.0 --out dist/   # 想改位置时显式给
    python tool/pack_sdk.py --tag sdk-v1.0.2 --no-docs     # 只出代码包

产物（默认落在仓库**外**的 `../产品需求/SDK交付/`，那是交付包归档处，`doc/` 保持整洁）：

    <产品需求>/SDK交付/kunjingai_offline_translate-<ver>.zip
      ├── README.md                  # 三步接入（客户先看这个）
      ├── docs/08-SDK接入文档.md      # 客户开发照着接（见下「文档」）
      ├── docs/09-SDK交付说明.md      # 商务与验收口径
      ├── docs/MANIFEST.txt          # 各文档 sha256 + 源路径
      ├── SHA256SUMS.txt             # 逐文件哈希，`sha256sum -c` 可直接验
      ├── pubspec.yaml / lib / android / assets ...
      └── example/                   # 空壳集成工程（零配置证据，不是可跑产物）

**文档**：08/09 的源在 `<仓库外的产品需求/doc/>`，**不在 git 里**，所以无法从 tag 复现。
出包时按工作区当前内容塞进 `docs/`，并把每份的 sha256 与源路径写进 `docs/MANIFEST.txt`，
同时计入 `SHA256SUMS.txt` —— 于是「同名不同内容」至少能被查出来，而不是靠记忆。
`--no-docs` 关掉这一段。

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

# 交付件默认归档处：仓库外的 `产品需求/SDK交付/`（与 doc/ 分开，doc 保持整洁）。
# 放这儿而不是 `flutter_app/dist/`：dist 是构建产物目录，已被 .gitignore，
# 客户要的包和「构建缓存」混在一起容易拿错。
OUT_DIR = REPO_ROOT.parent / "产品需求" / "SDK交付"

# 随包发布的文档：源在仓库外的 `产品需求/doc/`（见 `出包前必读`）。
DOC_DIR = REPO_ROOT.parent / "产品需求" / "doc"
DEFAULT_DOCS = ("08-SDK接入文档.md", "09-SDK交付说明.md")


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


def _load_docs(names) -> list[tuple[str, bytes, Path]]:
    """读随包文档。缺一份就直接失败 —— 静默少给，客户会以为我们没写。

    源在仓库外（`产品需求/doc/`），所以**不能**从 tag 复现；这里只按工作区当前内容读，
    并用 sha256 把「当时是哪一版」钉在 `docs/MANIFEST.txt` 里。
    """
    if not names:
        return []
    if not DOC_DIR.is_dir():
        raise SystemExit(f"文档目录不存在：{DOC_DIR}\n（本次不想带文档就加 --no-docs）")
    out = []
    for name in names:
        p = DOC_DIR / name
        if not p.is_file():
            raise SystemExit(f"缺文档 {name}：{p}\n（本次不想带文档就加 --no-docs）")
        out.append((f"docs/{name}", p.read_bytes(), p))
    return out


def _doc_manifest(docs: list[tuple[str, bytes, Path]]) -> bytes:
    """文档凭据：哈希 + 源路径。不含 mtime —— 否则同一份文档拷贝一次字节就变了。"""
    lines = [
        "# 随包文档清单",
        "# 这些文件不在 git 内（源在仓库外的 产品需求/doc/），无法由 tag 复现，",
        "# 故在此登记 sha256：日后若同名不同内容，`sha256sum -c` 与这份清单都能查出来。",
        "# sha256                                                            rel                              source",
    ]
    for rel, blob, src in docs:
        # 只写相对路径：绝对路径会把本机目录结构泄露给客户
        try:
            shown = src.relative_to(REPO_ROOT.parent).as_posix()
        except ValueError:
            shown = src.name
        lines.append(f"{_sha(blob)}  {rel}  {shown}")
    return ("\n".join(lines) + "\n").encode()


def pack(tag: str, out_dir: Path, with_docs: bool = True) -> int:
    commit = _resolve_tag(tag)
    ver = _pkg_version(commit)
    entries = _entries(commit)
    if not entries:
        raise SystemExit(f"{tag} 下 {PKG_REL} 是空的 —— tag 打错位置了？")

    docs = _load_docs(DEFAULT_DOCS if with_docs else ())

    sums = io.StringIO()
    for rel, blob in entries:
        sums.write(f"{_sha(blob)}  {rel}\n")
    for rel, blob, _src in docs:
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
        for rel, blob, _src in docs:
            put(rel, blob)
        if docs:
            put("docs/MANIFEST.txt", _doc_manifest(docs))
        put("SHA256SUMS.txt", sums_bytes)

    size = dst.stat().st_size
    print(f"tag      {tag} → {commit[:12]}")
    print(f"SDK 版本 {ver}")
    print(f"文件     {len(entries)} 个（+SHA256SUMS.txt）")
    if docs:
        print(f"文档     {'、'.join(rel for rel, _b, _s in docs)}")
        print(f"         （源在 产品需求/doc/，不在 git 内 → sha256 已记进 docs/MANIFEST.txt）")
    else:
        print("文档     未打包（--no-docs）")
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
    ap.add_argument("--out", type=Path, default=OUT_DIR,
                    help="产物目录（默认 ../产品需求/SDK交付；--out dist/ 可改回构建目录）")
    ap.add_argument("--no-docs", dest="docs", action="store_false",
                    help="不把 08/09 文档塞进 docs/（只出代码包）")
    a = ap.parse_args()
    return pack(a.tag, a.out.resolve(), a.docs)


if __name__ == "__main__":
    sys.exit(main())
