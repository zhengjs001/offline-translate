"""检查探针吐出来的 WAV：时长 / RMS / 峰值，用来判断「到底出没出音」。

听不到声音时的三件套：
- 时长：一句话（5~15 个音素）正常 1~5 秒，0.x 秒说明模型没生成，
  十几秒说明句子里混进了非语音 token；
- RMS：< 0.005 基本是静音或嗡嗡声；
- 峰值：接近 1.0 说明削顶，要降输入。
"""
import sys
import wave
import struct
import math
import glob
import os

ROWS = []
for path in sorted(glob.glob(os.path.join(sys.argv[1], '*.wav'))):
    with wave.open(path, 'rb') as w:
        n, sr, sw = w.getnframes(), w.getframerate(), w.getsampwidth()
        raw = w.readframes(n)
    if sw == 2:
        data = struct.unpack('<%dh' % n, raw)
        peak = max(abs(v) for v in data) / 32768.0 if n else 0.0
        rms = math.sqrt(sum((v / 32768.0) ** 2 for v in data) / n) if n else 0.0
    else:
        data = struct.unpack('<%df' % n, raw)
        peak = max(abs(v) for v in data) if n else 0.0
        rms = math.sqrt(sum(v * v for v in data) / n) if n else 0.0
    ROWS.append((os.path.basename(path), n / sr if sr else 0, rms, peak, sr))

w0 = max(len(r[0]) for r in ROWS) if ROWS else 10
print(f'{"file":<{w0}}  {"secs":>6}  {"rms":>7}  {"peak":>5}  {"sr":>6}  判断')
for name, secs, rms, peak, sr in ROWS:
    if rms < 0.005:
        verdict = '静音/失败'
    elif secs < 0.6:
        verdict = '太短'
    elif peak > 0.99:
        verdict = '削顶'
    else:
        verdict = 'OK'
    print(f'{name:<{w0}}  {secs:6.2f}  {rms:7.4f}  {peak:5.2f}  {sr:6d}  {verdict}')
