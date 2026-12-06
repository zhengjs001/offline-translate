import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/pcm_utils.dart';

const int kSr = 44100;

/// 单频正弦，[freq] Hz、[seconds] 秒、峰值 [amp]。
Float32List tone(double freq, {double seconds = 0.5, double amp = 0.5}) {
  final n = (kSr * seconds).round();
  final x = Float32List(n);
  for (var i = 0; i < n; i++) {
    x[i] = amp * math.sin(2 * math.pi * freq * i / kSr);
  }
  return x;
}

/// 跳过滤波器瞬态后取 RMS（比较电平用，等价于幅度谱的单点）。
double rms(Float32List x, {int skip = 4000}) {
  var s = 0.0;
  var c = 0;
  for (var i = skip; i < x.length; i++) {
    s += x[i] * x[i];
    c++;
  }
  return math.sqrt(s / c);
}

double gainDb(double freq) {
  final src = tone(freq);
  final out = PcmUtils.polishVitsVoice(src, sampleRate: kSr);
  return 20 * (math.log(rms(out) / rms(src)) / math.ln10);
}

void main() {
  group('polishVitsVoice', () {
    test('长度不变、无 NaN/Inf', () {
      final src = tone(440);
      final out = PcmUtils.polishVitsVoice(src, sampleRate: kSr);
      expect(out.length, src.length);
      for (final v in out) {
        expect(v.isFinite, isTrue);
      }
    });

    test('空输入原样返回', () {
      expect(PcmUtils.polishVitsVoice(Float32List(0)).length, 0);
    });

    // 频谱倾斜是「闷」的直接原因：原模型 100–300 Hz 比 2–4 kHz 高 17~20 dB。
    // 这里按频段验证整形方向，数值范围留足余量避免和具体实现绑死。
    test('低频被压低', () {
      expect(gainDb(150), lessThan(-2.0));
    });

    // 货架 f0 是「半增益点」：+2 dB 的 shelf 在 2.5 kHz 处就是 +1 dB，
    // 3 kHz 处约 +1.2 dB。这里只验方向，且必须**轻微** —— 抬多了就是沙沙。
    test('3 kHz 只轻微抬起（不能放大齿音）', () {
      final g = gainDb(3000);
      expect(g, greaterThan(0.5));
      expect(g, lessThan(3.0));
    });

    test('4 kHz 以上仍保留（不能把齿音也切了）', () {
      expect(gainDb(4000), greaterThan(-1.0));
    });

    // 4 阶巴特沃斯在截止频率之上按 -24 dB/oct 走，10.5 kHz 截止时
    // 13 kHz 约 -10 dB、16 kHz 约 -18 dB；高频货架的 +4 dB 会抵掉一部分。
    test('11 kHz 以上被切掉（上采样残渣）', () {
      expect(gainDb(13000), lessThan(-7.0));
      expect(gainDb(16000), lessThan(-12.0));
    });

    test('不产生削波：0.9 峰值的输入处理后仍 < 1.0', () {
      final src = tone(300, amp: 0.9);
      final out = PcmUtils.polishVitsVoice(src, sampleRate: kSr);
      // +4 dB 高频货架在 300 Hz 几乎不抬，但留一道断言防以后调参调出 clipping。
      for (final v in out) {
        expect(v.abs(), lessThan(1.0));
      }
    });
  });

  group('normalizeForPlayback', () {
    test('maxGain 生效：小信号不会被放大到满幅', () {
      final quiet = tone(440, amp: 0.02);
      // 默认 6 倍：0.02 * 6 = 0.12
      final a = PcmUtils.normalizeForPlayback(quiet);
      expect(rms(a) * math.sqrt2, closeTo(0.12, 0.01));
      // 中文走 4 倍：0.02 * 4 = 0.08
      final b = PcmUtils.normalizeForPlayback(quiet, maxGain: 4.0);
      expect(rms(b) * math.sqrt2, closeTo(0.08, 0.01));
    });

    test('已经够响的不放大', () {
      final loud = tone(440, amp: 0.5);
      final out = PcmUtils.normalizeForPlayback(loud, maxGain: 4.0);
      // 0.5 * 4 = 2.0 > 0.9，会按 0.9/peak 走，得到 0.9
      expect(rms(out) * math.sqrt2, closeTo(0.9, 0.02));
    });
  });
}
