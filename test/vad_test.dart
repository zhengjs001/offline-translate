import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/engine/asr/vad.dart';

const _sr = 16000;

/// 生成 [ms] 毫秒的样本：tone=true 时是语音（0.3 幅度正弦），否则是静音。
Float32List _tone(int ms, {bool tone = true, double amp = 0.3, double freq = 220}) {
  final n = _sr * ms ~/ 1000;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    out[i] = tone ? amp * math.sin(2 * math.pi * freq * i / _sr) : 0;
  }
  return out;
}

/// 模拟麦克风：把整段音频按 [chunk] 大小分块喂进去。
List<Float32List> _feed(VadSegmenter v, List<List<Float32List>> parts, {int chunk = 1600}) {
  final out = <Float32List>[];
  v.onSegment = (seg, _) => out.add(seg);
  for (final p in parts) {
    for (final piece in p) {
      var off = 0;
      while (off < piece.length) {
        final end = math.min(off + chunk, piece.length);
        v.add(Float32List.sublistView(piece, off, end));
        off = end;
      }
    }
  }
  v.flush();
  return out;
}

double _rms(Float32List s) {
  var sum = 0.0;
  for (final v in s) {
    sum += v * v;
  }
  return math.sqrt(sum / s.length);
}

void main() {
  test('两句话中间有停顿：切成两段，且不夹带大段静音', () {
    final v = VadSegmenter();
    final segs = _feed(v, [
      [_tone(500, tone: false)],
      [_tone(800)],
      [_tone(900, tone: false)],
      [_tone(1000)],
      [_tone(700, tone: false)],
    ]);

    expect(segs.length, 2, reason: '两次发声应收成两句');
    for (final s in segs) {
      final ms = s.length * 1000 / _sr;
      // 800/1000ms 的语音 + 200ms 预卷 + 150ms 尾垫，上限给到 1.6s
      expect(ms, lessThan(1600), reason: '句尾静音要被 hangover 吃掉，实际 ${ms}ms');
      expect(_rms(s), greaterThan(0.05), reason: '切出来的必须是真语音，不是静音');
    }
    // 1000ms 那句要比 800ms 那句长（预卷/尾垫是常数，不影响大小关系）
    expect(segs[1].length, greaterThan(segs[0].length));
  });

  test('短促爆音（150ms）当噪声丢弃', () {
    final v = VadSegmenter();
    final segs = _feed(v, [
      [_tone(400, tone: false)],
      [_tone(150)],
      [_tone(800, tone: false)],
    ]);
    expect(segs, isEmpty);
  });

  test('全程静音不出句', () {
    final v = VadSegmenter();
    final segs = _feed(v, [
      [_tone(2000, tone: false)],
    ]);
    expect(segs, isEmpty);
  });

  test('连续长语音超过上限会被强制切断，且不丢内容', () {
    final v = VadSegmenter(maxSegmentMs: 3000);
    final segs = _feed(v, [
      [_tone(7000)],
      [_tone(600, tone: false)],
    ]);
    expect(segs.length, greaterThanOrEqualTo(2), reason: '7s 必须按 3s 上限切开');
    final total = segs.fold<int>(0, (a, s) => a + s.length);
    // 切出来的总量应当接近 7s（允许预卷带来的少量重叠）
    expect(total / _sr, greaterThanOrEqualTo(6.5));
    for (final s in segs) {
      expect(s.length / _sr, lessThanOrEqualTo(3.2), reason: '单段不得超过上限');
    }
  });

  test('软切：到软切阈值后遇到能量低谷就收句，不等硬切', () {
    // 软切 1000ms、硬切 6000ms：说完 1.2s 后给一个 20ms 的极低能量帧，
    // 应当在这里收句，而不是等 6s。
    final v = VadSegmenter(softCutMs: 1000, maxSegmentMs: 6000, overlapMs: 0);
    final segs = _feed(v, [
      [_tone(1200)],
      [_tone(20, amp: 0.09)], // 换气：能量约为语音的 0.3，仍算语音但明显偏低
      [_tone(1200)],
      [_tone(800, tone: false)],
    ]);
    expect(segs.length, 2, reason: '低能量点应触发软切');
    for (final s in segs) {
      expect(s.length / _sr, lessThan(2.6), reason: '不该攒到硬切上限');
    }
  });

  test('软切关闭（默认 0）时不会提前切', () {
    final v = VadSegmenter(maxSegmentMs: 6000);
    final segs = _feed(v, [
      [_tone(1200)],
      [_tone(20, amp: 0.09)],
      [_tone(1200)],
      [_tone(800, tone: false)],
    ]);
    expect(segs.length, 1, reason: '没有软切就该是一整句');
    expect(segs.first.length / _sr, greaterThan(2.2));
  });

  test('切开的相邻两段有重叠音频', () {
    final v = VadSegmenter(
      softCutMs: 1000,
      maxSegmentMs: 6000,
      overlapMs: 200,
    );
    final segs = _feed(v, [
      [_tone(1200)],
      [_tone(20, amp: 0.09)],
      [_tone(1200)],
      [_tone(800, tone: false)],
    ]);
    expect(segs.length, 2);
    // 第二段开头必须带上一段的尾巴（200ms），否则切点上的字两边都缺
    expect(segs[1].length / _sr, greaterThan(1.35));
  });

  test('只有跟着上一段尾巴的段才标 continued', () {
    // 「叠」这个标记是切点去重的唯一闸门：标错了就是吞字（自然停顿的两段
    // 前缀相同也不能裁），漏标了就是重复上屏。所以它必须跟着音频事实走。
    final v = VadSegmenter(softCutMs: 1000, maxSegmentMs: 6000, overlapMs: 200);
    final marks = <bool>[];
    v.onSegment = (seg, cont) => marks.add(cont);
    void feed(List<Float32List> parts) {
      for (final p in parts) {
        for (var off = 0; off < p.length; off += 1600) {
          v.add(Float32List.sublistView(p, off, math.min(off + 1600, p.length)));
        }
      }
    }

    // 第一句：软切 → 第二段开头叠着尾巴
    feed([_tone(1200)]);
    feed([_tone(20, amp: 0.09)]);
    feed([_tone(1200)]);
    feed([_tone(800, tone: false)]);
    expect(marks, [false, true], reason: '首段没有重叠，被切出来那段才有');

    // 第二句：静音足够长（hangover 之后才起新句）→ 两段都是 false
    marks.clear();
    feed([_tone(1200)]);
    feed([_tone(1000, tone: false)]);
    feed([_tone(1200)]);
    feed([_tone(800, tone: false)]);
    expect(marks, [false, false], reason: '自然停顿切出来的段不带重叠');
  });

  test('overlapMs=0 时任何段都不标 continued', () {
    final v = VadSegmenter(softCutMs: 1000, maxSegmentMs: 2000, overlapMs: 0);
    final marks = <bool>[];
    v.onSegment = (seg, cont) => marks.add(cont);
    final parts = [_tone(5000), _tone(800, tone: false)];
    for (final p in parts) {
      for (var off = 0; off < p.length; off += 1600) {
        v.add(Float32List.sublistView(p, off, math.min(off + 1600, p.length)));
      }
    }
    expect(marks, isNotEmpty);
    expect(marks.every((m) => !m), isTrue);
  });

  test('切开的段内容不丢：总时长不短于原始语音', () {
    final v = VadSegmenter(softCutMs: 1000, maxSegmentMs: 2000, overlapMs: 0);
    final segs = _feed(v, [
      [_tone(5000)],
      [_tone(800, tone: false)],
    ]);
    expect(segs.length, greaterThanOrEqualTo(3));
    final total = segs.fold<int>(0, (a, s) => a + s.length) / _sr;
    expect(total, greaterThanOrEqualTo(4.9), reason: '切开不能丢内容');
  });

  test('稳态噪声会被自适应阈值压住，不会一直出句', () {
    final v = VadSegmenter();
    // 0.05 幅度的稳态底噪（比 thresholdFloor 0.008 大得多）
    final noise = Float32List(_sr * 3);
    for (var i = 0; i < noise.length; i++) {
      noise[i] = 0.05 * math.sin(2 * math.pi * 120 * i / _sr);
    }
    final out = <Float32List>[];
    v.onSegment = (seg, _) => out.add(seg);
    v.add(noise);
    v.flush();
    expect(out, isEmpty, reason: '阈值要跟着噪声底抬起来');
  });

  test('flush 会把还没等到句尾停顿的半句交出去', () {
    final v = VadSegmenter();
    final out = <Float32List>[];
    v.onSegment = (seg, _) => out.add(seg);
    v.add(_tone(1000));
    expect(out, isEmpty, reason: '还没收句');
    v.flush();
    expect(out.length, 1);
    expect(out.first.length / _sr, closeTo(1.2, 0.25));
  });

  test('pcm16 小端字节转浮点', () {
    final bytes = Uint8List.fromList([0x00, 0x00, 0x00, 0x40, 0x00, 0xC0]);
    final f = pcm16ToFloat32(bytes);
    expect(f.length, 3);
    expect(f[0], 0);
    expect(f[1], closeTo(0.5, 1e-6)); // 0x4000 = 16384
    expect(f[2], closeTo(-0.5, 1e-6)); // 0xC000 = -16384
  });

  group('暂停时的半句处理', () {
    test('pendingVoicedMs 只数真语音，不含预卷与静音尾巴', () {
      final v = VadSegmenter();
      v.add(_tone(500));
      expect(v.pendingVoicedMs, closeTo(500, 80));
      // 之后补 400ms 静音：句子还没收（hangover 600ms 没到），
      // 但有声时长不该被静音抬高。
      v.add(_tone(400, tone: false));
      expect(v.pendingVoicedMs, closeTo(500, 80));
    });

    test('discardPending 丢掉半句且不再回调', () {
      final v = VadSegmenter();
      final out = <Float32List>[];
      v.onSegment = (seg, _) => out.add(seg);
      v.add(_tone(800));
      v.discardPending();
      v.flush();
      expect(out, isEmpty, reason: '丢弃后 flush 不该再吐出一句');
    });

    test('discardPending 保留噪声底，flush 会清空缓冲所以两者不同', () {
      final v = VadSegmenter();
      // 先喂一段稳态噪声让噪声底收敛。
      for (var i = 0; i < 20; i++) {
        v.add(_tone(20, tone: false));
      }
      final before = v.threshold;
      v.discardPending();
      expect(v.threshold, closeTo(before, 1e-9), reason: '噪声底必须留下');
      v.reset();
      expect(v.threshold, lessThan(before + 1e-9), reason: 'reset 之后噪声底归零');
    });

    test('丢弃后继续录音，新的一句照常切出来', () {
      final v = VadSegmenter();
      final out = <Float32List>[];
      v.onSegment = (seg, _) => out.add(seg);
      v.add(_tone(300)); // 太短，暂停时会被丢
      v.discardPending();
      v.add(_tone(900));
      v.add(_tone(700, tone: false));
      expect(out.length, 1);
      expect(out.first.length / _sr, greaterThan(0.8));
    });
  });

  group('诊断计数', () {
    test('静音只有帧数和峰值，不算切句', () {
      final v = VadSegmenter();
      v.add(_tone(500, tone: false));
      final s = v.stats;
      expect(s.frames, greaterThan(0));
      expect(s.peak, lessThan(0.01));
      expect(s.segments, 0);
      expect(s.dropped, 0);
    });

    test('一句真语音记一次切句，且峰值明显高于阈值', () {
      final v = VadSegmenter();
      v.onSegment = (_, _) {};
      v.add(_tone(900));
      v.add(_tone(700, tone: false));
      final s = v.stats;
      expect(s.segments, 1);
      expect(s.voicedFrames, greaterThan(0));
      expect(s.peak, greaterThan(s.threshold * 3),
          reason: '0.3 幅度的音要远高于阈值，否则真机就是这行数字救不了场');
    });

    test('有声但不够 minSpeechMs 时记「弃」而不是「切句」', () {
      final v = VadSegmenter();
      v.onSegment = (_, _) {};
      // 200ms 有声 + 800ms 静音：能收出一段，但有声样本不到 400ms。
      v.add(_tone(200));
      v.add(_tone(800, tone: false));
      final s = v.stats;
      expect(s.segments, 0);
      expect(s.dropped, 1);
    });

    test('400ms 的短句不该被当噪声丢掉（onset 帧现在全计入有声）', () {
      final v = VadSegmenter();
      final out = <Float32List>[];
      v.onSegment = (seg, _) => out.add(seg);
      v.add(_tone(300, tone: false)); // 先让噪声底收敛
      v.add(_tone(400)); // 一句话：400ms，约等于「你好」
      v.add(_tone(800, tone: false)); // 句尾停顿

      final s = v.stats;
      expect(out.length, 1,
          reason: 'onset 的 3 帧全计入后正好够线；只算 1 帧会少 40ms 被丢掉');
      expect(s.segments, 1);
      expect(s.dropped, 0);
    });

    test('minSpeechMs=280 时 300ms 的极短句也能切出来', () {
      final v = VadSegmenter(minSpeechMs: 280);
      final out = <Float32List>[];
      v.onSegment = (seg, _) => out.add(seg);
      v.add(_tone(300, tone: false));
      v.add(_tone(300));
      v.add(_tone(800, tone: false));

      expect(out.length, 1, reason: '听译页用的就是这个门槛，否则两三字的短句永远不出字');
    });

    test('minSpeechMs=220 时 260ms 的「对/好」也能切出来', () {
      final v = VadSegmenter(minSpeechMs: 220);
      final out = <Float32List>[];
      v.onSegment = (seg, _) => out.add(seg);
      v.add(_tone(300, tone: false));
      v.add(_tone(260));
      v.add(_tone(800, tone: false));

      expect(out.length, 1,
          reason: '真机日志里被丢的段集中在 160~260ms，那是一个字的长度');
    });

    test('丢弃时记下最长有声时长，日志能区分「差一点」和「根本没声」', () {
      final v = VadSegmenter();
      v.onSegment = (_, _) {};
      v.add(_tone(300, tone: false));
      v.add(_tone(200)); // 200ms，够成段但不够长
      v.add(_tone(800, tone: false));

      final s = v.stats;
      expect(s.dropped, 1);
      expect(s.droppedMs, greaterThan(150));
      expect(s.droppedMs, lessThan(400));
    });

    test('resetStats 只清计数，不动噪声底与阈值', () {
      final v = VadSegmenter();
      for (var i = 0; i < 20; i++) {
        v.add(_tone(20, tone: false));
      }
      final before = v.threshold;
      v.add(_tone(900));
      v.resetStats();
      final s = v.stats;
      expect(s.frames, 0);
      expect(s.segments, 0);
      expect(s.peak, 0);
      expect(s.droppedMs, 0, reason: '弃最长也要跟着清，否则日志会一直报上一轮的数字');
      expect(v.threshold, closeTo(before, 1e-9), reason: '观测不能影响判定');
    });
  });
}
