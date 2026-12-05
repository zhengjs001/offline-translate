import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/tts/pcm_utils.dart';

/// 复现 App 的真实链路：Kokoro 原始输出首尾是 0、但带 +3.1% 直流，
/// 归一化减均值后首尾被平移成 −0.059，播放器起播/归零就成了两声「噗」。
///
/// 这一组断言锁的是「淡变之后首尾必须精确归 0」，以及「语音不能被削弱」。
void main() {
  const sr = 24000;

  /// 造一段和 Kokoro 同构的波形：直流 dc、首尾静音、中间是正弦。
  Float32List synthLike({
    double dc = 0.032,
    double leadMs = 30,
    double tailMs = 1000,
    double voiceMs = 1200,
    double amp = 0.18,
    double freq = 220,
  }) {
    final lead = (sr * leadMs / 1000).round();
    final voice = (sr * voiceMs / 1000).round();
    final tail = (sr * tailMs / 1000).round();
    final x = Float32List(lead + voice + tail);
    for (var i = 0; i < voice; i++) {
      x[lead + i] = dc + amp * math.sin(2 * math.pi * freq * i / sr);
    }
    // 静音段也有同样的直流偏置（Kokoro 就是这样：首样本为 0，但整句均值非 0）
    for (var i = 0; i < lead; i++) {
      x[i] = dc * i / lead;
    }
    for (var i = 0; i < tail; i++) {
      x[lead + voice + i] = dc * (1 - i / tail);
    }
    return x;
  }

  group('applyEdgeFade', () {
    test('归一化后的首尾阶跃被抹平到 0', () {
      final raw = synthLike();
      final normalized = PcmUtils.normalizeForPlayback(raw);

      // 前置条件：不淡变的话首尾确实是非零（这就是 bug 本身）
      expect(normalized.first.abs(), greaterThan(0.02),
          reason: '去直流把首样本平移成了非零值');
      expect(normalized.last.abs(), greaterThan(0.02));

      final faded = PcmUtils.applyEdgeFade(normalized, sampleRate: sr);
      expect(faded.first, 0.0, reason: '起播第一个样本必须是 0，否则就是一声阶跃');
      expect(faded.last, 0.0, reason: '结束时必须回到 0');
    });

    test('只在两端 5 ms 生效，语音起点不受影响', () {
      final raw = synthLike();
      final normalized = PcmUtils.normalizeForPlayback(raw);
      final faded = PcmUtils.applyEdgeFade(normalized, sampleRate: sr);

      const k = 120; // 24000 * 5 / 1000
      for (var i = k; i < faded.length - k; i++) {
        expect(faded[i], normalized[i], reason: '第 $i 个样本不应该被动过');
      }
      // 语音在 30 ms = 720 样本处开始，离 5 ms 淡变区有 100 个样本余量
      final voiceStart = (sr * 0.03).round();
      expect((faded[voiceStart] - normalized[voiceStart]).abs(), lessThan(1e-6));
    });

    test('淡变是升余弦而不是线性斜坡（两端一阶导为 0）', () {
      final x = Float32List(2000)..fillRange(0, 2000, 1.0);
      final y = PcmUtils.applyEdgeFade(x, sampleRate: sr);
      // 首样本的一阶差最小、中点附近最大：线性斜坡这里会是常数 1/k
      final d0 = y[1] - y[0];
      final dMid = y[59] - y[58];
      expect(d0, lessThan(dMid * 0.05), reason: '起点斜率应接近 0');
    });

    test('短到装不下淡变区时按一半收窄，不会把整句吃光', () {
      final x = Float32List(100)..fillRange(0, 100, 0.5);
      final y = PcmUtils.applyEdgeFade(x, sampleRate: sr);
      expect(y.length, 100);
      expect(y[0], 0.0);
      // 100 样本装不下两段 120 样本的淡变，按一半收窄后两段刚好相接，
      // 中点权重是升余弦的最后一个值 ≈ 0.999，不是被腰斩。
      expect(y[50], closeTo(0.5, 0.002));
    });

    test('空波形与单样本不崩', () {
      expect(PcmUtils.applyEdgeFade(Float32List(0)).length, 0);
      final one = Float32List.fromList([0.3]);
      expect(PcmUtils.applyEdgeFade(one).single, closeTo(0.3, 1e-6));
    });

    test('不修改入参（同一句重播时必须从原始波形重新淡变）', () {
      final raw = synthLike();
      final normalized = PcmUtils.normalizeForPlayback(raw);
      final snapshot = Float32List.fromList(normalized);
      PcmUtils.applyEdgeFade(normalized, sampleRate: sr);
      for (var i = 0; i < normalized.length; i += 53) {
        expect(normalized[i], snapshot[i],
            reason: '淡变后的波形必须重新播一次不累积衰减');
      }
    });
  });
}
