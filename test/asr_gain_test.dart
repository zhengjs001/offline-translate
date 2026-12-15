import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/engine/asr/onnx_asr_engine.dart';

/// 造一段指定峰值幅度的 200Hz 正弦（模型不跑，只验增益本身）。
Float32List tone(int ms, double amp, {int sampleRate = 16000}) {
  final n = ms * sampleRate ~/ 1000;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    out[i] = amp * math.sin(2 * math.pi * 200 * i / sampleRate);
  }
  return out;
}

double peakOf(Float32List pcm) {
  var peak = 0.0;
  for (final v in pcm) {
    final a = v.abs();
    if (a > peak) peak = a;
  }
  return peak;
}

void main() {
  group('段内峰值归一化（12-14 问题 C）', () {
    // 真机日志实测语音帧峰值中位 0.090 / 0.041 —— 远场录音，弱读音节贴底噪。
    test('小声段被拉到 0.7（−3 dBFS）', () {
      final out = OnnxAsrEngine.normalizePeakForAsr(tone(200, 0.1));
      expect(peakOf(out), closeTo(0.7, 0.01));
    });

    test('实测中线电平 0.09 会拿到约 +17.8 dB', () {
      final out = OnnxAsrEngine.normalizePeakForAsr(tone(200, 0.09));
      expect(peakOf(out), closeTo(0.7, 0.01));
    });

    test('增益封顶 +20 dB：0.02 只到 0.2，不会被硬拉到 0.7', () {
      // 信噪比已经不够的段，再拉只会把噪声一起抬起来。
      final out = OnnxAsrEngine.normalizePeakForAsr(tone(200, 0.02));
      expect(peakOf(out), closeTo(0.2, 0.005));
    });

    test('已经够响的段原样返回 —— 只放大不压缩', () {
      final src = tone(200, 0.8);
      expect(identical(OnnxAsrEngine.normalizePeakForAsr(src), src), isTrue);
    });

    test('纯底噪段原样返回 —— 放大只会让静音更爱吐「嗯」', () {
      final src = tone(200, 0.005);
      expect(identical(OnnxAsrEngine.normalizePeakForAsr(src), src), isTrue);
    });

    test('空段不崩', () {
      final src = Float32List(0);
      expect(identical(OnnxAsrEngine.normalizePeakForAsr(src), src), isTrue);
    });

    test('放大后不削波（峰值不超过 0.7）', () {
      final out = OnnxAsrEngine.normalizePeakForAsr(tone(160, 0.3));
      expect(peakOf(out), lessThanOrEqualTo(0.7001));
    });

    test('不改动入参 —— VAD 与 AsrGate 用的必须是原始能量', () {
      final src = tone(160, 0.05);
      final before = peakOf(src);
      OnnxAsrEngine.normalizePeakForAsr(src);
      expect(peakOf(src), closeTo(before, 1e-9));
    });
  });
}
