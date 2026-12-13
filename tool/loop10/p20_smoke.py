#!/usr/bin/env python3
# P20 冒烟：TTS 下载中反复「暂停 → 继续」三次，验证 6107 不会停在
# 「下载已暂停：文件校验失败」，也不需要人工点继续才能收尾。
#
# 判据（从 DiagLog 读）：
#   - 出现 `归位 paused ... code=sha` → 失败（旧行为复现）
#   - 出现 `校验失败自愈` → 自愈触发（可接受，说明坏前缀被识别并重下）
#   - 出现 `前缀尾部全零` / `续传范围不符` → 新防线生效
#   - 最终 UI 出现「检查更新」或「全部下载完成」→ 通过
import subprocess, time, re, os, sys

ADB = "adb"
PKG = "com.kunjing.yileme"
LOG = "/sdcard/Android/data/%s/files/DiagLog.txt" % PKG
OUT = os.path.dirname(os.path.abspath(__file__)) + "/p20"
os.makedirs(OUT, exist_ok=True)


def adb(*a):
    return subprocess.run([ADB, *a], capture_output=True, text=True).stdout


def tap(x, y):
    adb("shell", "input", "tap", str(x), str(y))


def dump():
    adb("shell", "uiautomator", "dump", "/sdcard/_p20_ui.xml")
    return adb("shell", "cat", "/sdcard/_p20_ui.xml")


def nodes(xml):
    out = []
    for m in re.finditer(
        r'content-desc="([^"]*)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', xml
    ):
        out.append((m.group(1), *(int(v) for v in m.groups()[1:])))
    return out


def tap_desc(xml, want, prefix=False):
    for d, x0, y0, x1, y1 in nodes(xml):
        hit = d.startswith(want) if prefix else d == want
        if hit and (x1 - x0) > 0 and (y1 - y0) > 0:
            tap((x0 + x1) // 2, (y0 + y1) // 2)
            return True
    return False


def tts_state():
    xml = dump()
    ns = nodes(xml)
    tts_y = mt_y = None
    for d, x0, y0, x1, y1 in ns:
        if d == '语音合成 TTS':
            tts_y = y0
        elif d == '翻译引擎 MT':
            mt_y = y0
    if tts_y is None:
        return None, None, xml
    hi = mt_y if mt_y else 3000
    pct = None
    btn = None
    for d, x0, y0, x1, y1 in ns:
        if not (tts_y <= y0 < hi):
            continue
        if re.fullmatch(r'\d+%', d):
            pct = int(d[:-1])
        if d in ('下载', '暂停', '继续', '检查更新') and (x1 - x0) > 0:
            if btn is None or y0 < btn[2]:
                btn = (d, (x0 + x1) // 2, y0, (y0 + y1) // 2)
    return pct, btn, xml


def dismiss(xml):
    for d, x0, y0, x1, y1 in nodes(xml):
        if d in ('知道了', '取消', '关闭') and (x1 - x0) > 0 and (y1 - y0) > 0:
            tap((x0 + x1) // 2, (y0 + y1) // 2)
            return True
    return False


def go_home_tab():
    xml = dump()
    if not tap_desc(xml, '首页'):
        adb("shell", "input", "keyevent", "4")
        time.sleep(1.2)
        tap_desc(dump(), '首页')
    time.sleep(1.2)


def go_resource():
    xml = dump()
    if not tap_desc(xml, '资源包'):
        go_home_tab()
        tap_desc(dump(), '资源包')
    time.sleep(1.2)
    xml = dump()
    if not tap_desc(xml, '去资源包'):
        if tap_desc(xml, '取消'):
            time.sleep(1)
            tap_desc(dump(), '资源包')
            time.sleep(1.2)
            tap_desc(dump(), '去资源包')
    time.sleep(1.2)


def clear_cache():
    dismiss(dump())
    time.sleep(1)
    go_home_tab()
    tap_desc(dump(), '我的')
    time.sleep(1.2)
    tap_desc(dump(), '清理缓存', prefix=True)
    time.sleep(1.2)
    tap_desc(dump(), '清除')
    time.sleep(2)
    tap_desc(dump(), '同意')   # P11 协议弹窗：按用户要求绕过，不修
    time.sleep(1)
    go_resource()


def logtext():
    return adb("shell", "cat " + LOG)


def main():
    adb("shell", "am", "start", "-n", PKG + "/.MainActivity")
    time.sleep(2)
    clear_cache()

    pct, btn, xml = tts_state()
    print("起跑 pct=%s btn=%s" % (pct, btn[0] if btn else None), flush=True)
    if not btn or btn[0] != '下载':
        print("!! TTS 不在可下载态，放弃")
        return 2
    tap(btn[1], btn[3])
    time.sleep(3)

    t0 = time.time()
    cycles = 0
    max_pct = 0
    deadline = time.time() + 900
    final = None
    while time.time() < deadline:
        pct, btn, xml = tts_state()
        if pct is not None and pct > max_pct:
            max_pct = pct
        name = btn[0] if btn else None
        if name == '检查更新' or '全部下载完成' in xml:
            final = 'done'
            break
        if name == '继续' or '文件校验失败' in xml:
            # 这一条就是旧 bug 的 UI 证据：不该出现
            final = 'stuck_sha'
            print("!! 出现「%s」pct=%s" % ('继续' if name == '继续' else '校验失败提示', pct), flush=True)
            break
        if name == '暂停' and cycles < 3 and pct is not None and pct >= 8 + cycles * 8:
            print("暂停 #%d pct=%s" % (cycles + 1, pct), flush=True)
            tap(btn[1], btn[3])
            time.sleep(4)
            pct2, btn2, _ = tts_state()
            if btn2 and btn2[0] == '继续':
                tap(btn2[1], btn2[3])
            cycles += 1
            time.sleep(2)
            continue
        time.sleep(2)

    dur = int(time.time() - t0)
    logs = logtext()
    interesting = [
        l for l in logs.splitlines()
        if re.search(r'校验不符|校验失败自愈|前缀尾部全零|续传范围不符|归位 paused|'
                     r'前缀移交|保留 \d+ 字节|即时结算|进度停滞', l)
    ]
    with open(os.path.join(OUT, 'diag_tail.txt'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(interesting))

    print("结果 final=%s 用时=%ds 暂停次数=%d 最高pct=%s" % (final, dur, cycles, max_pct))
    print("---- DiagLog 关键行 ----")
    for l in interesting[-40:]:
        print(l)
    ok = final == 'done'
    print("P20 冒烟：%s" % ("通过" if ok else "失败"))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
