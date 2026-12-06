import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/pcm_utils.dart';

/// 复现 App 的真实链路：Kokoro 原始输出首尾是 0、但带 +3.1% 直流，
/// 归一化减均值后首尾被平移成 −0.059，播放器起播/归零就成了两声「噗」。
///
/// 这一组断言锁的是「淡变之后首尾必须精确归 0」，以及「语音不能被削弱」。
void main() {
  const sr = 24000;

  /// 造一段和 Kokoro 同构的波形：**静音段原始值是 0、语音段带直流偏置**。
  ///
  /// 这一点是根因的关键：Kokoro 输出的首尾本来就是精确 0（实测起点 −0.0000），
  /// 是归一化「减整句均值」把它平移到 −mean×gain，变成一条恒定直流。
  /// 如果这里把静音段也写成 dc，就复现不出真实行为。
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
    final x = Float32List(lead + voice + tail); // 静音段保持 0
    for (var i = 0; i < voice; i++) {
      x[lead + i] = dc + amp * math.sin(2 * math.pi * freq * i / sr);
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

  group('removeDcOffset', () {
    test('尾部 1 秒的恒定直流被压到 1e-6 以下（这就是收尾那声「噗」）', () {
      final raw = synthLike(); // 静音段带 dc，归一化后整段是恒定直流
      final normalized = PcmUtils.normalizeForPlayback(raw);
      final dc = normalized.last;
      expect(dc.abs(), greaterThan(0.02), reason: '前置条件：尾部确实是直流台阶');

      final fixed = PcmUtils.removeDcOffset(normalized, sampleRate: sr);
      final tail = fixed.sublist(fixed.length - (sr * 0.5).round());
      for (final v in tail) {
        expect(v.abs(), lessThan(1e-6), reason: '尾部半秒不该再有直流');
      }
    });

    test('首样本与尾样本都是 0（预热的意义）', () {
      final normalized = PcmUtils.normalizeForPlayback(synthLike());
      final fixed = PcmUtils.removeDcOffset(normalized, sampleRate: sr);
      expect(fixed.first, 0.0);
      expect(fixed.last.abs(), lessThan(1e-6),
          reason: '不预热的话首样本会等于 -dc，阶跃只是换了个位置');
    });

    test('语音段几乎不受影响：80 Hz 以上的能量与峰值都不动', () {
      final raw = synthLike(amp: 0.2, freq: 220);
      final normalized = PcmUtils.normalizeForPlayback(raw);
      final fixed = PcmUtils.removeDcOffset(normalized, sampleRate: sr);

      // 取中间纯语音的 200 ms
      final s = (sr * 0.6).round();
      final e = (sr * 0.8).round();
      double rms(Float32List x) {
        var acc = 0.0;
        for (var i = s; i < e; i++) {
          acc += x[i] * x[i];
        }
        return math.sqrt(acc / (e - s));
      }

      final before = rms(normalized);
      final after = rms(fixed);
      expect(after / before, greaterThan(0.95), reason: '语音不该被削掉 5% 以上');
      expect(after / before, lessThan(1.05));
    });

    test('纯直流输入整条归零，不会留下残段', () {
      final x = Float32List(4800)..fillRange(0, 4800, 0.25);
      final y = PcmUtils.removeDcOffset(x, sampleRate: sr);
      for (final v in y) {
        expect(v.abs(), lessThan(1e-9));
      }
    });

    test('空波形不崩', () {
      expect(PcmUtils.removeDcOffset(Float32List(0)).length, 0);
    });
  });
}
