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

/// 造一段「稀疏说话」的音频：默认 500ms 一个周期、其中只有 100ms 出声（20%）。
///
/// 对应真机日志里那种 4~5 秒的正常句子 —— 中间有换气、弱读、句间停顿，
/// voiced 占比只有 6%~26%（12-09 10:48 / 10:55 的句子就是这样被丢的）。
Float32List sparseSpeech(
  int ms, {
  double amp = 0.15,
  int sampleRate = 16000,
  int periodMs = 500,
  int voicedMs = 100,
}) {
  final n = ms * sampleRate ~/ 1000;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    final t = i / sampleRate;
    final posMs = (t * 1000) % periodMs;
    if (posMs >= voicedMs) {
      out[i] = 0.002;
      continue;
    }
    final a = amp * (0.6 + 0.4 * math.sin(2 * math.pi * 3 * t));
    out[i] = a * math.sin(2 * math.pi * 180 * t) + 0.002;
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
    test('提示音段：不再靠 voiced 占比拦，交给文本层兜底', () {
      // 12-09 起 voiced 占比门槛从 0.35 降到 0.10。提示音（约 20%）和真实
      // 语音（12%~35%）在这条判据上完全重叠 —— 靠它拦提示音必然误杀真话，
      // 而误杀的代价是「用户说了句子凭空消失」。所以提示音改由文本层拦它
      // 那几种典型输出。
      expect(gate.reject(beep(ms: 500), '嗯'), contains('text:filler'));
      expect(gate.reject(beep(ms: 500), '。'), 'text:empty');
      expect(
        gate.reject(beep(ms: 500), 'Thanks for watching.'),
        contains('text:phrase'),
      );
    });

    test('真实语音的 voiced 只有 20% 也不能丢（回归：10:48 五句全被吞）', () {
      // 日志现场：4~5 s 的正常句子 voiced 12%~26%，旧阈值 0.35 全判非语音。
      final why = gate.rejectAudio(sparseSpeech(4700));
      expect(why, isNull);
    });

    test('voiced 只有 6% 的真话也不能丢（回归：10:57 剩余那条误杀）', () {
      // 10:57 新包里仍有一条 `丢 解码前 2.0s audio:transient voiced=9%`；
      // 旧包 10:55 那批是 6% / 8% / 13%。说话轻、句子长时占比天然很低。
      final why = gate.rejectAudio(
        sparseSpeech(2600, periodMs: 1000, voicedMs: 60),
      );
      expect(why, isNull);
    });

    test('整段只有一次爆音（碰麦）仍然拦得住', () {
      // 4 s 里只有 40 ms 有能量：这才是这条判据真正该拦的东西。
      final why = gate.rejectAudio(
        sparseSpeech(4000, periodMs: 4000, voicedMs: 40),
      );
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
