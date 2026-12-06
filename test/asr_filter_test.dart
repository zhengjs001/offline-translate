import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/engine/asr/asr_filter.dart';

/// 造一段「像人说话」的音频：120ms 一个音节（90ms 有声 + 30ms 停顿），
/// 音节内还有幅度起伏。
///
/// 必须是起伏的：稳态正弦在 [AsrGate] 里会被 `peak/noise` 判成 flat —— 那正是
/// 风扇声的特征，不是话。
Float32List speechLike(int ms, {double amp = 0.15, int sampleRate = 16000}) {
  final n = ms * sampleRate ~/ 1000;
  final out = Float32List(n);
  const sylMs = 120;
  const voicedMs = 90;
  for (var i = 0; i < n; i++) {
    final t = i / sampleRate;
    final posMs = (t * 1000) % sylMs;
    if (posMs >= voicedMs) {
      out[i] = 0.002; // 词间停顿的底噪
      continue;
    }
    final a = amp * (0.6 + 0.4 * math.sin(2 * math.pi * 3 * t));
    out[i] = a * math.sin(2 * math.pi * 180 * t) + 0.002;
  }
  return out;
}

/// 提示音：40ms 时间常数指数衰减的 1kHz 短音，之后是底噪。
Float32List beep({int ms = 500, double amp = 0.3, int sampleRate = 16000}) {
  final n = ms * sampleRate ~/ 1000;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    final t = i / sampleRate;
    out[i] = amp * math.exp(-t / 0.04) * math.sin(2 * math.pi * 1000 * t) + 0.001;
  }
  return out;
}

/// 稳态噪声（空调、风扇）：幅度几乎不变的 200Hz。
Float32List steady(double amp, {int ms = 800, int sampleRate = 16000}) {
  final n = ms * sampleRate ~/ 1000;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    out[i] = amp * math.sin(2 * math.pi * 200 * i / sampleRate);
  }
  return out;
}

void main() {
  const gate = AsrGate.instance;

  group('A 文本层：短段 + 填充词', () {
    test('正常句子保留', () {
      expect(gate.reject(speechLike(1500), '今天天气不错'), isNull);
    });

    test('短段的「嗯」被丢', () {
      final why = gate.reject(speechLike(600), '嗯。');
      expect(why, isNotNull);
      expect(why, contains('text:filler'));
    });

    test('「嗯嗯」这种重复语气词也丢', () {
      expect(gate.reject(speechLike(700), '嗯嗯'), contains('text:filler'));
    });

    test('「系统」整句被丢（提示音误识别）', () {
      expect(gate.reject(speechLike(800), '系统。'), contains('text:filler'));
    });

    test('英文静音幻觉也丢', () {
      expect(
        gate.reject(speechLike(900), 'Thanks for watching.'),
        contains('text:phrase'),
      );
    });

    test('真实应答「好的」不能丢 —— 黑名单不收回应用语', () {
      expect(gate.reject(speechLike(600), '好的。'), isNull);
    });

    test('长段里的「嗯」保留：那是句子的开头被切在语气词后', () {
      expect(gate.reject(speechLike(2000), '嗯，我觉得可以'), isNull);
    });

    test('纯标点直接丢', () {
      expect(gate.reject(speechLike(800), '。'), 'text:empty');
      expect(gate.reject(speechLike(800), '   '), 'text:empty');
    });
  });

  group('B 音频层：不像人声的段', () {
    test('提示音「叮」被丢（有效语音占比低）', () {
      final why = gate.reject(beep(ms: 500), '滴');
      expect(why, isNotNull);
      expect(why, contains('audio:transient'));
    });

    test('极轻的段被丢（峰值低于地板）', () {
      // 文本用中性词，确认是音频层拦的，不是词表。
      expect(gate.reject(steady(0.005), '我们'), contains('audio:tooQuiet'));
    });

    test('稳态噪声被丢（峰值/噪声底接近 1）', () {
      final why = gate.reject(steady(0.05), '嗯啊');
      // 文本不命中（长度 2 但不在词表），只能靠音频层拦。
      expect(why, isNotNull);
      expect(why, contains('audio:flat'));
    });

    test('正常语音不会被音频层误杀', () {
      // 文本用一个不在词表里的中性词，确认音频层单独不拦。
      expect(gate.reject(speechLike(1200), '我们出发'), isNull);
    });
  });

  group('边界', () {
    test('空文本', () {
      expect(gate.reject(speechLike(800), ''), 'text:empty');
    });

    test('帧数不足 3 时不判音频层（样本太少，比值不可信）', () {
      // 40ms = 2 帧；文本中性 → 保留。
      expect(gate.reject(speechLike(40), '喂'), isNull);
    });

    test('空 PCM 不崩', () {
      expect(gate.reject(Float32List(0), '嗯'), contains('text:filler'));
    });
  });
}
