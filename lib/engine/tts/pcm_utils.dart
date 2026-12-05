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

  /// 响度归一：去直流 + 峰值拉到 0.9。
  ///
  /// 实测各引擎原始输出峰值差别很大（Melo 0.13，Supertonic 0.31~0.41），不归一
  /// 会出现「换引擎后忽大忽小」。统一拉到 0.9 并硬限幅，既提音量也保证句与句
  /// 之间响度一致。
  static Float32List normalizeForPlayback(Float32List x) {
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
    final gain = math.min(0.9 / peak, 6.0);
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
