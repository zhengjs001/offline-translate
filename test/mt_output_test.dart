import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/mt/qwen3_engine.dart';

/// 输出清洗与「自述泄漏」判定。
///
/// 这两条是 12-09 那次「好，开始。→ 一整段英文独白」的直接对策：
/// - 预填开引号后，模型会在结尾补一个闭合引号，必须删掉且不能误删成对引号；
/// - 万一还是跑偏，得有判据把它认出来，否则界面上就是一堵墙。
void main() {
  group('cleanOutput', () {
    test('预填引号留下的落单闭合引号被删掉', () {
      expect(Qwen3MtEngine.cleanOutput('Okay, start."'), 'Okay, start.');
      expect(Qwen3MtEngine.cleanOutput('好的，我们开始吧。"'), '好的，我们开始吧。');
    });

    test('成对引号整体包裹时只去一层', () {
      expect(Qwen3MtEngine.cleanOutput('"Okay, start."'), 'Okay, start.');
      expect(Qwen3MtEngine.cleanOutput('“好的，开始。”'), '好的，开始。');
    });

    test('译文内部的成对引号不动', () {
      const s = 'He said "ok" and left.';
      expect(Qwen3MtEngine.cleanOutput(s), s);
    });

    test('模型给第一句套引号再往下写时，那对引号要被剥掉', () {
      // 12-09 19:35:03 真机原样输出（原文「我们开始测试。我说中文，你说英语。」）：
      // 它把第一句当引文括起来，引号成对出现，旧规则一条都没命中，屏幕上就带着引号。
      expect(
        Qwen3MtEngine.cleanOutput(
            '"Let\'s start testing." I speak Chinese, you speak English.'),
        "Let's start testing. I speak Chinese, you speak English.",
      );
    });

    test('只有开头一个引号（没闭合）也被去掉', () {
      expect(Qwen3MtEngine.cleanOutput('"Let\'s start'), "Let's start");
    });

    test('整句一对引号仍然只去一层，不会把内容吃掉', () {
      expect(Qwen3MtEngine.cleanOutput('"Okay, start."'), 'Okay, start.');
    });

    test('未闭合的 think 块被截断，闭合的整块被摘掉', () {
      expect(Qwen3MtEngine.cleanOutput('<think>我先想想怎么翻'),
          '');
      expect(Qwen3MtEngine.cleanOutput('<think>\n\n</think>\n\nHello'), 'Hello');
    });

    test('特殊标记被清掉', () {
      expect(Qwen3MtEngine.cleanOutput('Hello<|im_end|>'), 'Hello');
    });
  });

  group('looksLikeLeak', () {
    test('认出 4-bit 的自述旁白', () {
      const leak = "Okay, let's start by understanding the context. The user provided "
          'a Chinese sentence: "好，开始。" which translates to "Okay, start." in '
          'English. Now, I need to translate this into English.';
      expect(Qwen3MtEngine.looksLikeLeak(leak, '好，开始。'), isTrue);
    });

    test('认出中文侧的自述', () {
      expect(
        Qwen3MtEngine.looksLikeLeak('这句话的意思是“这个是多少？”在中文中通常翻译为“这个是多少？”',
            'How much is this?'),
        isTrue,
      );
    });

    test('正常译文不误判（短句按倍数也不越界）', () {
      expect(Qwen3MtEngine.looksLikeLeak('Okay, start.', '好，开始。'), isFalse);
      expect(Qwen3MtEngine.looksLikeLeak('I.', '我。'), isFalse);
      expect(
        Qwen3MtEngine.looksLikeLeak(
          'We must complete the testing before the feature is launched.',
          '这个功能上线之前我们需要先做完测试。',
        ),
        isFalse,
      );
      expect(Qwen3MtEngine.looksLikeLeak('好的，让我们开始吧。', "Okay, let's start."),
          isFalse);
    });

    test('原文很长时，长度判据不会因为译文短而误判', () {
      const src = '这个方案的成本太高了，需要重新评估，尤其是硬件采购这一块，'
          '如果今年不解决，明年预算会更紧张。';
      expect(Qwen3MtEngine.looksLikeLeak('This plan is too expensive to implement.', src),
          isFalse);
    });

    test('空输出不算泄漏', () {
      expect(Qwen3MtEngine.looksLikeLeak('', '好'), isFalse);
    });
  });

  // 12-15：整段 prefill 回传 [1,S,151936] logits，S>≈110 时 Android 侧
  // ByteArrayOutputStream 翻倍申请 128MB 撑爆 256MB Java 堆 → OOM 闪退。
  // 方案是分块喂（每块 ≤ prefillChunkTokens）、最后 1 个 token 单独出 logits。
  group('prefillRanges', () {
    test('单 token / 空输入不分块（全部交给最后一步）', () {
      expect(Qwen3MtEngine.prefillRanges(0), isEmpty);
      expect(Qwen3MtEngine.prefillRanges(1), isEmpty);
      expect(Qwen3MtEngine.prefillRanges(2), [(0, 1)]);
    });

    test('块首尾相接覆盖 [0, n-1)，最后 1 个 token 不进块', () {
      for (final n in [3, 32, 33, 35, 118, 551]) {
        final ranges = Qwen3MtEngine.prefillRanges(n);
        expect(ranges.first.$1, 0, reason: 'n=$n 必须从 0 开始');
        expect(ranges.last.$2, n - 1, reason: 'n=$n 必须正好覆盖到倒数第 2 个');
        for (var i = 0; i < ranges.length; i++) {
          final (a, b) = ranges[i];
          expect(b, greaterThan(a), reason: 'n=$n 不允许空块');
          expect(b - a, lessThanOrEqualTo(Qwen3MtEngine.prefillChunkTokens),
              reason: 'n=$n 单块不得超过上限（回传体量约束）');
          if (i > 0) expect(a, ranges[i - 1].$2, reason: 'n=$n 块间不许有缝');
        }
      }
    });

    test('块数是 ceil((n-1)/chunk)，118 token 时 4 块', () {
      expect(Qwen3MtEngine.prefillRanges(118).length, 4);
      expect(Qwen3MtEngine.prefillRanges(118),
          [(0, 32), (32, 64), (64, 96), (96, 117)]);
    });

    test('单块 logits 回传体量远低于 64MB 翻倍线', () {
      const bytesPerToken = 151936 * 4; // float32 × 词表
      const chunkBytes = Qwen3MtEngine.prefillChunkTokens * bytesPerToken;
      expect(chunkBytes, lessThan(64 * 1024 * 1024));
      expect(chunkBytes, 32 * 607744); // 19.4 MB
    });
  });
}
