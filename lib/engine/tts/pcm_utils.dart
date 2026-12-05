import 'dart:math' as math;
import 'dart:typed_data';

/// 端侧 TTS 输出后处理的公共工具。
///
/// 这些方法原来长在 `KokoroTtsEngine` 上。Kokoro 退役后，中文（MeloTTS）与
/// Supertonic）都要用同一套响度归一与 WAV 封装 —— 引擎只该负责「文本 → 浮点
/// 波形」，格式转换不该跟某一家引擎绑死，所以独立出来。
class PcmUtils {
  PcmUtils._();

  /// 兜底采样率；MeloTTS 与 Supertonic 都是 44.1 kHz，调用时按实际值传。
  static const int defaultSampleRate = 48000;

  /// 中文（MeloTTS / VITS）播放前的音色整形。
  ///
  /// 这个模型的两个硬伤都不是量化的锅，fp32 一样有：
  /// - **发闷**：100–300 Hz 比 2–4 kHz 高 17~20 dB，正常语音只有 12~15 dB。
  /// - **毛刺/金属感**：`resampling_rate` 是 22050，有效带宽只到 11 kHz；
  ///   11 kHz 以上是声码器逐级上采样的边缘过渡带，能量低但相位杂乱。
  ///
  /// 处理原则是**只削峰、不抬峰**：把低频堆积压掉，「闷」就解决了（倾斜
  /// 从 17~20 降到 12~14 dB）；高频只轻抬 2 dB，因为任何高频提升都会把
  /// 量化噪声和齿音一起放大 —— 上一版抬 4 dB，用户反馈「更刺」，这是自伤。
  ///
  /// 另外 2 kHz 以上的货架中心必须留在 2.5 kHz 左右而不是 3 kHz 以上，
  /// 4~8 kHz 是齿音区，抬那里会直接变成「毛刺」。
  static Float32List polishVitsVoice(
    Float32List x, {
    int sampleRate = 44100,
  }) {
    if (x.isEmpty) return x;
    final y = Float32List.fromList(x);
    _Biquad.lowShelf(250, sampleRate, -6.0).apply(y);
    _Biquad.highShelf(2500, sampleRate, 2.0).apply(y);
    // 两级串联 = 4 阶，过渡带比单级陡一倍；截止放在 10.5 kHz，
    // 尽量少伤 8~10 kHz 的齿音（那是清晰度的一部分）。
    _Biquad.lowpass(10500, sampleRate).apply(y);
    _Biquad.lowpass(10500, sampleRate).apply(y);
    return y;
  }

  /// 响度归一：去直流 + 峰值拉到 0.9。
  ///
  /// 实测各引擎原始输出峰值差别很大（Melo 0.13，Supertonic 0.31~0.41），不归一
  /// 会出现「换引擎后忽大忽小」。统一拉到 0.9 并硬限幅，既提音量也保证句与句
  /// 之间响度一致。
  ///
  /// [maxGain] 是放大上限。中文模型底噪偏高，拉满 6 倍会把句间静音段的
  /// 嘶声一起抬到可闻（线性放大不改变信噪比，但把噪底推过了听觉门限），
  /// 所以中文走 4 倍，峰值约 0.64，响度够用且不放大嘶声。
  static Float32List normalizeForPlayback(
    Float32List x, {
    double maxGain = 6.0,
  }) {
    if (x.isEmpty) return x;
    var mean = 0.0;
    for (final v in x) {
      mean += v;
    }
    mean /= x.length;

    var peak = 0.0;
    for (final v in x) {
      final a = (v - mean).abs();
      if (a > peak) peak = a;
    }
    // 近乎静音（合成失败 / 全是停顿）就别强行放大成噪音。
    if (peak < 1e-3) return x;

    // 只放大不压缩：本来就够响的不动，避免把削波引进来。
    final gain = math.min(0.9 / peak, maxGain);
    if (gain <= 1.0) return x;

    final out = Float32List(x.length);
    for (var i = 0; i < x.length; i++) {
      out[i] = ((x[i] - mean) * gain).clamp(-1.0, 1.0);
    }
    return out;
  }

  /// 浮点波形 → PCM16 单声道 WAV（给 audioplayers 直接播）。
  static Uint8List toWav(
    Float32List pcm, {
    int sampleRate = defaultSampleRate,
  }) {
    final n = pcm.length;
    final out = Uint8List(44 + n * 2);
    final bd = ByteData.sublistView(out);
    void ascii(int off, String s) {
      for (var i = 0; i < s.length; i++) {
        out[off + i] = s.codeUnitAt(i);
      }
    }

    ascii(0, 'RIFF');
    bd.setUint32(4, 36 + n * 2, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    bd.setUint32(16, 16, Endian.little);
    bd.setUint16(20, 1, Endian.little); // PCM
    bd.setUint16(22, 1, Endian.little); // mono
    bd.setUint32(24, sampleRate, Endian.little);
    bd.setUint32(28, sampleRate * 2, Endian.little);
    bd.setUint16(32, 2, Endian.little);
    bd.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    bd.setUint32(40, n * 2, Endian.little);
    for (var i = 0; i < n; i++) {
      final v = (pcm[i].clamp(-1.0, 1.0) * 32767).round();
      bd.setInt16(44 + i * 2, v, Endian.little);
    }
    return out;
  }
}

/// 二阶 IIR 段，系数按 RBJ Audio EQ Cookbook 算，实现用直接 I 型。
///
/// 只在播放前跑一遍（一句几秒音频约几十万样本），用 double 累加器，
/// 不追求 SIMD 级性能；系数在构造时就按 a0 归一过。
class _Biquad {
  _Biquad(this._b0, this._b1, this._b2, this._a1, this._a2);

  final double _b0, _b1, _b2, _a1, _a2;

  /// 巴特沃斯低通（Q = 1/√2，无增益起伏）。串联两级即 4 阶。
  factory _Biquad.lowpass(double f0, int fs, {double q = 0.7071}) {
    final w0 = 2 * math.pi * f0 / fs;
    final cosW = math.cos(w0);
    final alpha = math.sin(w0) / (2 * q);
    final a0 = 1 + alpha;
    return _Biquad(
      (1 - cosW) / 2 / a0,
      (1 - cosW) / a0,
      (1 - cosW) / 2 / a0,
      -2 * cosW / a0,
      (1 - alpha) / a0,
    );
  }

  /// 低频货架，[gainDb] 为负即衰减该频率以下的堆积。
  factory _Biquad.lowShelf(double f0, int fs, double gainDb) {
    final a = math.pow(10, gainDb / 40).toDouble();
    final w0 = 2 * math.pi * f0 / fs;
    final cosW = math.cos(w0);
    // S = 1（斜率取标准值），(1/S - 1) 项为 0。
    final alpha = math.sin(w0) / 2 * math.sqrt(2.0);
    final k = 2 * math.sqrt(a) * alpha;
    final a0 = (a + 1) + (a - 1) * cosW + k;
    return _Biquad(
      a * ((a + 1) - (a - 1) * cosW + k) / a0,
      2 * a * ((a - 1) - (a + 1) * cosW) / a0,
      a * ((a + 1) - (a - 1) * cosW - k) / a0,
      -2 * ((a - 1) + (a + 1) * cosW) / a0,
      ((a + 1) + (a - 1) * cosW - k) / a0,
    );
  }

  /// 高频货架，[gainDb] 为正即抬升该频率以上的清晰度。
  factory _Biquad.highShelf(double f0, int fs, double gainDb) {
    final a = math.pow(10, gainDb / 40).toDouble();
    final w0 = 2 * math.pi * f0 / fs;
    final cosW = math.cos(w0);
    final alpha = math.sin(w0) / 2 * math.sqrt(2.0);
    final k = 2 * math.sqrt(a) * alpha;
    final a0 = (a + 1) - (a - 1) * cosW + k;
    return _Biquad(
      a * ((a + 1) + (a - 1) * cosW + k) / a0,
      -2 * a * ((a - 1) + (a + 1) * cosW) / a0,
      a * ((a + 1) + (a - 1) * cosW - k) / a0,
      2 * ((a - 1) - (a + 1) * cosW) / a0,
      ((a + 1) - (a - 1) * cosW - k) / a0,
    );
  }

  /// 原地滤波。
  void apply(Float32List x) {
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0;
    for (var i = 0; i < x.length; i++) {
      final v = x[i];
      final o = _b0 * v + _b1 * x1 + _b2 * x2 - _a1 * y1 - _a2 * y2;
      x2 = x1;
      x1 = v;
      y2 = y1;
      y1 = o;
      x[i] = o;
    }
  }
}
