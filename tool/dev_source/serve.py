#!/usr/bin/env python3
"""本地资源源（W8 真机联调用）。

比 `python -m http.server` 多两件事：
1. **支持 HTTP Range**（断点续传必需）——标准库的 SimpleHTTPRequestHandler
   会忽略 Range 直接回 200，真机上就看不到续传行为。
2. **打印每条请求的 Range 与返回码**，真机联调时能直接在终端看到
   「bytes=196608- 」这类续传请求是否真的发生。

用法：
    python tool/dev_source/serve.py --dir tool/dev_source/out --port 8080
然后用局域网 IP 构建：
    flutter build apk --debug --dart-define=PKG_BASE_URL=http://192.168.x.x:8080
"""

import argparse
import os
import re
import socket
import sys
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RANGE_RE = re.compile(r"bytes=(\d*)-(\d*)")


def lan_ips():
    ips = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ips.append(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if ip not in ips and not ip.startswith("127."):
                ips.append(ip)
    except OSError:
        pass
    return ips


class RangeHandler(BaseHTTPRequestHandler):
    root = "."
    # 限速 KB/s（0 = 不限）。局域网几十 MB/s，一眨眼就下完，
    # 真机上根本来不及点「暂停」；限速后进度条和续传才看得见。
    throttle_kbps = 0
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 静音默认日志，改用结构化输出
        pass

    def _resolve(self):
        rel = self.path.split("?", 1)[0].lstrip("/")
        target = os.path.normpath(os.path.join(self.root, rel))
        root_abs = os.path.abspath(self.root)
        if not os.path.abspath(target).startswith(root_abs):
            return None  # 防目录穿越
        return target

    def do_HEAD(self):
        self._serve(head_only=True)

    def do_GET(self):
        self._serve(head_only=False)

    def _serve(self, head_only: bool):
        target = self._resolve()
        if target is None or not os.path.isfile(target):
            self._log(HTTPStatus.NOT_FOUND, "-", "-")
            self.send_error(HTTPStatus.NOT_FOUND, "Not Found")
            return

        size = os.path.getsize(target)
        ctype = "application/json" if target.endswith(".json") else "application/octet-stream"
        rng = self.headers.get("Range")
        start, end, code = 0, size - 1, HTTPStatus.OK

        if rng:
            m = RANGE_RE.match(rng.strip())
            if m:
                g1, g2 = m.group(1), m.group(2)
                if g1 == "" and g2:  # bytes=-N：末尾 N 字节
                    start = max(0, size - int(g2))
                    end = size - 1
                else:
                    start = int(g1)
                    end = int(g2) if g2 else size - 1
                end = min(end, size - 1)
                if start > end or start >= size:
                    self._log(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE, rng, "-")
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                code = HTTPStatus.PARTIAL_CONTENT

        length = end - start + 1
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        if code == HTTPStatus.PARTIAL_CONTENT:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        self._log(code, rng or "-", f"{start}-{end}/{size}")

        if head_only:
            return
        with open(target, "rb") as f:
            f.seek(start)
            remaining = length
            while remaining > 0:
                chunk = f.read(min(64 * 1024, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return
                remaining -= len(chunk)
                if self.throttle_kbps > 0:
                    time.sleep(len(chunk) / (self.throttle_kbps * 1024))

    def _log(self, code, rng, span):
        sys.stdout.write(f"[{code}] {self.path}  Range={rng}  {span}\n")
        sys.stdout.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default="tool/dev_source/out")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--throttle", type=int, default=0, help="限速 KB/s（0 = 不限）")
    args = ap.parse_args()

    root = os.path.abspath(args.dir)
    if not os.path.isdir(root):
        sys.exit(f"目录不存在：{root}（先跑 build_fixtures.dart）")

    RangeHandler.root = root
    RangeHandler.throttle_kbps = args.throttle
    server = ThreadingHTTPServer((args.host, args.port), RangeHandler)
    print(f"本地资源源：{root}")
    print(f"监听：http://{args.host}:{args.port}" + (f"  限速 {args.throttle} KB/s" if args.throttle else "  不限速"))
    for ip in lan_ips():
        print(f"真机可用：--dart-define=PKG_BASE_URL=http://{ip}:{args.port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止")


if __name__ == "__main__":
    main()
