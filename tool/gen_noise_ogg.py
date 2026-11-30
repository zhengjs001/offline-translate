"""生成 W12 白噪音 10 段无缝循环 ogg。

纯程序化 DSP（粉噪/棕噪 + 带通 + 调幅 + 脉冲/鸟鸣），不依赖外部素材、无版权问题。
运行：python tool/gen_noise_ogg.py
输出：assets/audio/<scene>.ogg
"""

from pathlib import Path

import numpy as np
import soundfile as sf

SR = 22050
DURATION = 10.0
LENGTH = int(SR * DURATION)
FADE = int(0.3 * SR)  # 首尾交叉淡化，保证 loop 无 click
OUT_DIR = Path(__file__).resolve().parents[1] / "assets" / "audio"


def white(rng, n):
    return rng.standard_normal(n)


def pink(rng, n):
    """频域 1/sqrt(f) 塑形，均值化后归一化。"""
    spec = np.fft.rfft(white(rng, n))
    freq = np.maximum(np.fft.rfftfreq(n, 1 / SR), 1e-6)
    spec = spec / np.sqrt(freq)
    out = np.fft.irfft(spec, n)
    return out / (out.std() + 1e-9)


def brown(rng, n):
    """积分白噪，低频为主。"""
    out = np.cumsum(white(rng, n))
    out -= out.mean()
    return out / (out.std() + 1e-9)


def bandpass(x, lo, hi):
    spec = np.fft.rfft(x)
    freq = np.fft.rfftfreq(len(x), 1 / SR)
    spec *= (freq >= lo) & (freq <= hi)
    return np.fft.irfft(spec, len(x))


def amplitude_mod(x, freq, depth):
    t = np.arange(len(x)) / SR
    env = 1 - depth + depth * (0.5 + 0.5 * np.sin(2 * np.pi * freq * t))
    return x * env


def clicks(rng, n, rate, decay_ms, amp):
    """随机瞬态脉冲（雨滴 / 木柴爆裂 / 杯碟）。"""
    out = np.zeros(n)
    count = int(n / SR * rate)
    pos = rng.integers(0, n, count)
    decay = max(1, int(SR * decay_ms / 1000))
    env = np.exp(-np.arange(decay) / (decay / 4))
    for p in pos:
        seg = out[p:min(n, p + decay)]
        seg[:] += amp * rng.standard_normal() * env[: len(seg)]
    return out


def chirps(rng, n, rate, freq, dur_ms, amp):
    """短促扫频音（鸟鸣 / 虫鸣）。"""
    out = np.zeros(n)
    count = int(n / SR * rate)
    duration = int(SR * dur_ms / 1000)
    pos = rng.integers(0, n - duration, count)
    t = np.arange(duration) / SR
    for p in pos:
        sweep = np.sin(2 * np.pi * (freq * t + 220 * t * t))
        out[p : p + duration] += amp * sweep * np.hanning(duration)
    return out


def normalize(x):
    return np.tanh(x / (np.max(np.abs(x)) + 1e-9)) * 0.72


def seamless(y):
    """把尾部 FADE 交叉到头部，循环播放无 click。"""
    x = y[:LENGTH].copy()
    w = np.linspace(0, 1, FADE)
    x[:FADE] = y[:FADE] * (1 - w) + y[LENGTH : LENGTH + FADE] * w
    return x


def build(seed, fn):
    rng = np.random.default_rng(seed)
    return seamless(normalize(fn(rng, LENGTH + FADE)))


SCENES = {
    "rain": lambda r, n: pink(r, n) * 0.55
    + bandpass(white(r, n), 1200, 9000) * 0.45
    + clicks(r, n, 35, 6, 0.25),
    "wave": lambda r, n: amplitude_mod(brown(r, n), 0.075, 0.72)
    + bandpass(white(r, n), 300, 1800) * 0.12,
    "fire": lambda r, n: brown(r, n) * 0.45
    + clicks(r, n, 14, 22, 0.9)
    + pink(r, n) * 0.25,
    "forest": lambda r, n: pink(r, n) * 0.28
    + bandpass(white(r, n), 1500, 6000) * 0.12
    + chirps(r, n, 0.7, 2600, 90, 0.35),
    "cricket": lambda r, n: bandpass(white(r, n), 3500, 6500) * 0.15
    + chirps(r, n, 1.6, 4400, 55, 0.5),
    "cafe": lambda r, n: pink(r, n) * 0.35
    + bandpass(white(r, n), 180, 900) * 0.45
    + clicks(r, n, 2.5, 35, 0.3),
    "wind": lambda r, n: amplitude_mod(bandpass(brown(r, n), 80, 1400), 0.055, 0.65)
    + pink(r, n) * 0.15,
    "stream": lambda r, n: amplitude_mod(bandpass(white(r, n), 600, 6000), 0.28, 0.35)
    + brown(r, n) * 0.15,
    "thunder": lambda r, n: pink(r, n) * 0.5
    + bandpass(white(r, n), 1500, 8000) * 0.35
    + clicks(r, n, 28, 8, 0.2)
    + amplitude_mod(brown(r, n), 0.09, 0.85) * 0.6,
    "night": lambda r, n: pink(r, n) * 0.12 + chirps(r, n, 0.35, 3200, 70, 0.18),
}


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    total = 0
    for i, (name, fn) in enumerate(SCENES.items()):
        x = build(1000 + i, fn)
        path = OUT_DIR / f"{name}.ogg"
        sf.write(path, x, SR, format="OGG", subtype="VORBIS")
        size = path.stat().st_size
        total += size
        print(f"{name:8s} {len(x)/SR:4.1f}s  {size/1024:7.1f} KiB")
    print(f"TOTAL    {len(SCENES)} files  {total/1024/1024:.2f} MiB")


if __name__ == "__main__":
    main()
