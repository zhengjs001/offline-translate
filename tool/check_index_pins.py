#!/usr/bin/env python3
"""校验内置 index 的下载引用：钉的 commit 是否仍指向那批字节。

背景：`assets/index/stable.json` 里每个包的 `sources.*.ref` 必须是 40 位 commit
sha。写 `master` 或 tag 时，同一份 App 在不同时间会下到不同字节 —— 线上出现
「同版本装出不同模型」，且无从复现。钉 commit 之后还有第二个问题：**谁去确认
这个 commit 指向的就是审过的那批文件？** 就是这个脚本。

用法（需要联网，不用登录）：

    python tool/check_index_pins.py            # 逐包核对，发现漂移退出码 2
    python tool/check_index_pins.py --fix      # 打印可直接粘贴的新 sources 块

核对方式（两条独立路径互证）：
1. 仓库文件接口 `repo/files?Revision=<ref>&Root=<manifest 目录>` 返回该 manifest
   的 `Revision`（最后一次修改它的提交）与 `Sha256`；
2. 真去 `resolve/<ref>/<manifest 路径>` 下载字节算 SHA256。

两者一致 = 该 commit 确实包含这份清单；`Revision` 与本包 ref 不同 = 清单在钉住
之后又被改过（漂移），脚本会给出应该改成的提交号。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
INDEX = REPO_ROOT / "packages/kunjingai_offline_translate/assets/index/stable.json"
API = "https://modelscope.cn/api/v1/models"
RESOLVE = "https://modelscope.cn/models"


def _get_json(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "yileme-pin-check/1"})
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.loads(r.read().decode())


def _get_bytes(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=90) as r:
        return r.read()


def _manifest_meta(repo: str, ref: str, path: str) -> tuple[str, str]:
    """返回 (该文件最后一次修改它的提交号, 该文件 SHA256)。"""
    parent = str(Path(path).parent.as_posix())
    url = f"{API}/{repo}/repo/files?Revision={urllib.parse.quote(ref)}&Root={urllib.parse.quote(parent)}"
    data = _get_json(url)["Data"]["Files"]
    for f in data:
        if f["Path"] == path:
            return f["Revision"], f["Sha256"]
    raise LookupError(f"仓库 {repo} 在 {ref} 下找不到 {path}")


def check(fix: bool) -> int:
    root = json.loads(INDEX.read_text(encoding="utf-8"))
    drift = 0
    print(f"{'包':24s} {'ref':12s} {'远端提交':12s} 状态")
    print("-" * 78)
    for pkg in root["packages"]:
        name = f"{pkg['id']}/{pkg.get('variant', '')}".rstrip("/")
        for region, src in pkg["sources"].items():
            repo, ref = src["repo"], src["ref"]
            path = pkg["manifest"]
            got_sha = hashlib.sha256(
                _get_bytes(f"{RESOLVE}/{repo}/resolve/{ref}/{path}")
            ).hexdigest()
            rev, api_sha = _manifest_meta(repo, ref, path)
            ok = got_sha == api_sha
            suffix = "" if region == "cn" else f" ({region})"
            if ok and rev == ref:
                print(f"{name:24s} {ref[:10]:12s} {rev[:10]:12s} OK{suffix}")
            elif ok:
                # 内容对得上，但清单后来又被改过 —— 现在还能下到已审计的字节，
                # 一旦远端 GC/force-push 就会变 404，尽早改到新提交。
                print(f"{name:24s} {ref[:10]:12s} {rev[:10]:12s} 可下但非最新{suffix}")
                drift += 1
                if fix:
                    print(f'{region}: {{"repo": "{repo}", "ref": "{rev}"}},')
            else:
                print(f"{name:24s} {ref[:10]:12s} {rev[:10]:12s} 字节不一致{suffix}"
                      f"（index 期望 {api_sha[:10]}，实得 {got_sha[:10]}）")
                drift += 1
                if fix:
                    print(f'{region}: {{"repo": "{repo}", "ref": "{rev}"}},')
    print("-" * 78)
    if drift:
        print(f"{drift} 处需要更新" + ("（上面已打印新 ref，粘贴替换即可）" if fix else "，加 --fix 看新 ref"))
        return 2
    print("全部命中已审计的字节")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--fix", action="store_true", help="打印可直接粘贴的新 sources 块")
    return check(ap.parse_args().fix)


if __name__ == "__main__":
    sys.exit(main())
