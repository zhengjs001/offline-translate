"""通过 GitHub Git Data API 推送本地提交（github.com:443 被网络阻断时的兜底）。

只在 git push 不可用时使用；产物是远端 main 上一个新 commit，内容与本地 HEAD 一致。
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

REPO_DIR = r"D:/AI/project/lixianFy APP/flutter_app"
ENV_FILE = os.path.expanduser("~/.config/test-release.env")
BASE_REF = "auto"  # 远端当前 main，由 API 实查（本地 origin/main 引用会过期）


def load_env():
    env = {}
    with open(ENV_FILE, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def api(path, method="GET", body=None, token=None):
    url = "https://api.github.com" + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    req.add_header("User-Agent", "yileme-release")
    if data:
        req.add_header("Content-Type", "application/json")
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            detail = e.read().decode()[:600]
            if e.code in (401, 403, 404):
                raise SystemExit("API %s %s -> %s %s" % (method, path, e.code, detail))
            print("! API %s %s -> %s %s" % (method, path, e.code, detail), flush=True)
            if attempt == 3:
                raise
            time.sleep(1.5 * (attempt + 1))
        except Exception:
            if attempt == 3:
                raise
            time.sleep(1.5 * (attempt + 1))


def git(*args):
    return subprocess.run(["git", "-C", REPO_DIR] + list(args),
                          capture_output=True, text=True, check=True).stdout


def main():
    env = load_env()
    token = env.get("GITHUB_TOKEN")
    repo = env.get("GITHUB_REPO", "")
    if not token or not repo:
        raise SystemExit("缺 GITHUB_TOKEN / GITHUB_REPO")
    slug = repo.replace("https://github.com/", "").replace(".git", "").strip("/")
    print("repo:", slug)

    head = git("rev-parse", "HEAD").strip()
    msg = git("log", "-1", "--pretty=%B").strip()
    # 远端 head 一律实查：本地的 origin/main 是 fetch 留下的旧引用，
    # 拿它当 parent 会 422「not a fast forward」。
    if BASE_REF == "auto":
        parent = api("/repos/%s/git/ref/heads/main" % slug, token=token)["object"]["sha"]
        has_parent = subprocess.run(["git", "-C", REPO_DIR, "cat-file", "-e", parent],
                                    capture_output=True).returncode == 0
        # API 推出来的 commit 本地没有（git push 不参与），此时 parent 不能当
        # diff 基线 —— 但它的内容等于「上次推上去的那个本地 commit」，用
        # PUSH_DIFF_FROM 指过去即可。
        diff_base = parent
        if not has_parent:
            fallback = os.environ.get("PUSH_DIFF_FROM", "")
            if not fallback:
                raise SystemExit(
                    "远端 head %s 本地没有。若它就是上次推的本地 commit 的镜像，"
                    "用 PUSH_DIFF_FROM=<本地sha> 指定 diff 基线。" % parent[:8])
            diff_base = fallback.strip()
            print("远端 head 本地缺失，diff 基线改用:", diff_base[:8])
    else:
        parent = git("rev-parse", BASE_REF).strip()
        diff_base = parent
    parent_tree = api("/repos/%s/git/commits/%s" % (slug, parent), token=token)["tree"]["sha"]
    print("本地 HEAD:", head[:8], "| 远端:", parent[:8])

    raw = git("diff", "--name-status", diff_base, head)
    entries, deletes = [], []
    for line in raw.splitlines():
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        st, path = parts[0], parts[-1]
        full = os.path.join(REPO_DIR, path)
        if st == "D":
            deletes.append(path)
        elif os.path.isfile(full):
            entries.append((path, full))
    print("待上传 %d 个，待删除 %d 个" % (len(entries), len(deletes)))

    done = 0

    def upload(item):
        nonlocal done
        path, full = item
        with open(full, "rb") as f:
            content = base64.b64encode(f.read()).decode()
        r = api("/repos/%s/git/blobs" % slug, "POST",
                {"content": content, "encoding": "base64"}, token)
        done += 1
        if done % 25 == 0:
            print("  ... %d/%d" % (done, len(entries)), flush=True)
        return {"path": path, "mode": "100644", "type": "blob", "sha": r["sha"]}

    with ThreadPoolExecutor(max_workers=6) as pool:
        tree = list(pool.map(upload, entries))
    for p in deletes:
        tree.append({"path": p, "mode": "100644", "type": "blob", "sha": None})

    new_tree = api("/repos/%s/git/trees" % slug, "POST",
                   {"base_tree": parent_tree, "tree": tree}, token)["sha"]
    commit = api("/repos/%s/git/commits" % slug, "POST",
                 {"message": msg, "tree": new_tree, "parents": [parent]}, token)["sha"]
    api("/repos/%s/git/refs/heads/main" % slug, "PATCH", {"sha": commit, "force": False}, token)
    print("✅ 远端 main ->", commit)
    print("   对比:", "https://github.com/%s/commit/%s" % (slug, commit))


if __name__ == "__main__":
    sys.exit(main())
