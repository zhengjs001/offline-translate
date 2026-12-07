import 'dart:math' as math;
import 'dart:typed_data';

/// 端侧 TTS 输出后处理的公共工具。
///
/// 这些方法原来长在 `KokoroTtsEngine` 上。抽出来是因为中文与多语种两个引擎都要
/// 同一套响度归一与 WAV 封装 —— 引擎只该负责「文本 → 浮点波形」，格式转换不该
/// 跟某一家引擎绑死。
class PcmUtils {
  PcmUtils._();

  /// 兜底采样率；调用时按实际值传（Kokoro 24 kHz，Supertonic 44.1 kHz）。
  static const int defaultSampleRate = 48000;

  /// VITS 系模型（44.1 kHz）播放前的音色整形。
  ///
  /// 现在的中文引擎 Kokoro 是 24 kHz 原生合成，**不用**这套 —— 原因是它压
  /// 250 Hz / 切 10.5 kHz，套到 Kokoro 上只会把正常高频切掉、听感变闷
  /// （见 `tts_service` 里同一处的说明）。保留是因为它有独立测试，
  /// 将来接回 VITS 音色可以直接用。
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

  /// 去掉静音段残留的直流 —— 播放**结束**那一声「噗」的真正原因。
  ///
  /// [normalizeForPlayback] 减掉整句均值后，Kokoro 的首尾静音并没有变成 0，
  /// 而是变成一条**恒定直流**：实测「你好。」尾部 1 秒每个样本都是 −0.05921，
  /// 标准差 0。5 ms 淡变只抹掉最后 5 ms，前面 995 ms 仍是满幅直流，
  /// 功放被它偏置着，播放一结束直流突然撤掉 —— 就是收尾的那声「噗」。
  ///
  /// 一阶高通（截止 19 Hz）把它滤掉。关键在于**预热**：`prevX` 初始化为
  /// `x[0]`，于是 `y[0] = x[0] - prevX = 0`。不预热的话高通会把直流变成
  /// 「首样本跳变 + 指数衰减」，阶跃只是换了个位置，等于没修。
  ///
  /// 实测（Kokoro 中文，处理前尾部 1 秒是恒定 −0.059）：
  /// - 首 / 尾样本：0.00000 / −0.00000
  /// - 尾部 1 秒最大绝对值：1e-8（原来 0.059）
  /// - 语音段 RMS：−0.3 ~ −0.8 dB（去掉的正是那点直流能量）
  /// - 80–200 Hz 能量：−0.02 dB，音色不受影响
  static Float32List removeDcOffset(
    Float32List x, {
    int sampleRate = defaultSampleRate,
    double cutoffHz = 19.0,
  }) {
    if (x.isEmpty) return x;
    final r = 1.0 - 2 * math.pi * cutoffHz / sampleRate;
    final out = Float32List(x.length);
    var prevX = x[0];
    var prevY = 0.0;
    for (var i = 0; i < x.length; i++) {
      final v = x[i] - prevX + r * prevY;
      prevX = x[i];
      prevY = v;
      out[i] = v;
    }
    return out;
  }

  /// 首尾淡变：消掉播放起止的阶跃（用户听到的「开始/结束各一声杂音」）。
  ///
  /// 起因是 [normalizeForPlayback] 去直流：Kokoro 中文输出带 +3.1%~+3.6% 的
  /// 直流偏置，减掉整句均值后，**原本精确为 0 的首尾静音变成 −mean×gain**。
  /// 实测「你好。」gain 4.41 → 首尾 −0.059（PCM16 里 −1953 LSB，满量程 5.9%）。
  /// 播放器从数字静音起播、结束归零，这两处非零值就是那两声「噗」。
  ///
  /// 直流段本身由 [removeDcOffset] 清掉；这里保留是因为「静音结束、语音开始」
  /// 那一瞬如果样本值已经不小，仍是阶跃。5 ms 在静音区里，碰不到语音。
  ///
  /// 只作用于两端：Kokoro 前静音 20~400 ms、后静音 760~1060 ms，Supertonic
  /// 首尾同样静音，5 ms 碰不到语音。样本数不足两倍淡变长度时按一半收窄，
  /// 免得把整句吃光（极端情况直接不动）。
  ///
  /// 用升余弦而不是线性斜坡：线性斜坡两端有折角，会在频谱上散出二次谐波，
  /// 安静环境下听起来像极轻的「嗒」，等于换了一种杂音。
  static Float32List applyEdgeFade(
    Float32List x, {
    int sampleRate = defaultSampleRate,
    double fadeMs = 5.0,
  }) {
    if (x.isEmpty) return x;
    final k = math.min((sampleRate * fadeMs / 1000).round(), x.length ~/ 2);
    if (k <= 1) return x;
    final out = Float32List.fromList(x);
    for (var i = 0; i < k; i++) {
      final w = 0.5 - 0.5 * math.cos(math.pi * i / k);
      out[i] *= w;
      out[x.length - 1 - i] *= w;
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
