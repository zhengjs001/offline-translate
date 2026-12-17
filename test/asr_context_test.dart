import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/onnx_asr_engine.dart';

/// 上下文 prompt 接力（12-14 第一档 ④）。
///
/// 问题：`防御 / 翻译`、人名、专名这类同音字，只看这 2~6 秒的音频永远在几个
/// 候选之间摇摆，而「上一句刚说过什么」是免费的强约束。
///
/// 这里守四条：
/// 1. 历史 token 插在 assistant 头之后、`language X` **之前**（Whisper 的
///    `<|startofprev|>` 槽位）；
/// 2. 只有强制语种时才插 —— 否则会把「先吐 header」这条结构打乱；
/// 3. 最多 20 个 token，取**末尾**（要的是刚说完的半句）；
/// 4. 模型原样复读时按 id 前缀摘掉，错一个就整段保留。
void main() {
  const languageId = OnnxAsrEngine.debugLanguageId;
  const asrTextId = OnnxAsrEngine.debugAsrTextId;

  group('拼进 prompt 的位置', () {
    test('历史 token 落在 assistant 头之后、language 之前', () {
      final ids = OnnxAsrEngine.debugPromptIds(
        srcLang: 'zh',
        contextIds: const [101, 202],
      );
      final at = ids.indexOf(languageId);
      expect(at, greaterThan(2));
      // 紧挨着 language 的两个位置就是历史 token，顺序不能反。
      expect(ids.sublist(at - 2, at), const [101, 202]);
      // 尾部仍是 `language X<asr_text>`，强制语种的机制一点没变。
      expect(ids.sublist(at), const [languageId, 8453, asrTextId]);
    });

    test('没给上下文时序列与原来逐字节一致（回归）', () {
      expect(
        OnnxAsrEngine.debugPromptIds(srcLang: 'zh'),
        OnnxAsrEngine.debugPromptIds(srcLang: 'zh', contextIds: const []),
      );
    });

    test('空上下文等价于不接力', () {
      final plain = OnnxAsrEngine.debugPromptIds(srcLang: 'en');
      final empty = OnnxAsrEngine.debugPromptIds(
        srcLang: 'en',
        contextIds: const [],
      );
      expect(empty, plain);
    });

    test('语种没强制（表里没有的 code）时一律不插上下文', () {
      // 这条路 prompt 结束在 assistant 头，模型要先自己吐 `language Y<asr_text>`。
      // 插了上下文它会直接接着正文写，整段被当正文 → 屏幕上复读上一句。
      expect(
        OnnxAsrEngine.debugPromptIds(srcLang: 'xx', contextIds: const [7, 8]),
        OnnxAsrEngine.debugPromptIds(srcLang: 'xx'),
      );
    });
  });

  group('业务热词注入', () {
    test('中文热词进 system 消息（官方 context 通道），英文不插', () {
      final was = OnnxAsrEngine.hotwordPromptEnabled;
      addTearDown(() => OnnxAsrEngine.hotwordPromptEnabled = was);
      OnnxAsrEngine.hotwordPromptEnabled = false;
      final zhOff = OnnxAsrEngine.debugPromptIds(srcLang: 'zh');
      final enOff = OnnxAsrEngine.debugPromptIds(
        srcLang: 'en',
        contextIds: const [101, 202],
      );
      OnnxAsrEngine.hotwordPromptEnabled = true;
      final zhNoCtx = OnnxAsrEngine.debugPromptIds(srcLang: 'zh');
      final zhOn = OnnxAsrEngine.debugPromptIds(
        srcLang: 'zh',
        contextIds: const [101, 202],
      );
      final enOn = OnnxAsrEngine.debugPromptIds(
        srcLang: 'en',
        contextIds: const [101, 202],
      );
      // 中文：空 system 段（5tok）换成带热词的 system 段（5+热词tok）
      final hotCount = OnnxAsrEngine.debugHotwordTokenCount;
      expect(hotCount, 52); // 18 个热词（鼎合丰加权改走 decoder logit bias）
      expect(zhOn.length - zhOff.length - 2, hotCount); // +2 是 ctx
      expect(zhNoCtx.length - zhOff.length, hotCount);
      expect(enOn, enOff);
      // 热词必须在 system 段里（第一个 <|im_end|> 之前），不能落在 assistant 前缀里：
      // 8140 放在 `language X` 前面时模型会把词表当续写文本复读出来。
      final systemEnd = zhNoCtx.indexOf(151645); // <|im_end|>
      expect(systemEnd, 3 + hotCount);
      // 尾部仍是 上下文 + language X + <asr_text>
      final at = zhOn.indexOf(languageId);
      expect(zhOn.sublist(at - 2, at), const [101, 202]);
      expect(zhOn.sublist(at), const [languageId, 8453, asrTextId]);
    });

    test('模型复读热词表时整句判为复读（≥6 个热词）', () {
      expect(
        OnnxAsrEngine.debugIsHotwordEcho(
          '热词：译了么、同传听译、面对面、翻译、会议、文字、拍照、鼎合丰、坤靖、鼎峥、用维、雅乐、AWEI、AI、天气、深圳、中文、英语。',
        ),
        isTrue,
      );
      expect(OnnxAsrEngine.debugIsHotwordEcho('我们下午两点在二楼咖啡厅碰面。'), isFalse);
      // 正常句子里零星出现一两个热词不算
      expect(OnnxAsrEngine.debugIsHotwordEcho('翻译这个会议的文字记录'), isFalse);
      // 截短的复读（连续 3 个词表词）也要拦住
      expect(OnnxAsrEngine.debugIsHotwordEcho('译了么、同传听译、面对面'), isTrue);
    });

    test('12-17 用户截图：同声听译变体的词表复读也要拦住', () {
      const echo = '译了么、同声听译、面对面、';
      expect(OnnxAsrEngine.debugIsHotwordEcho(echo), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('译了'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('译了么、同声'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial(echo), isTrue);
      // 正常句只提到变体热词，不能误伤
      expect(OnnxAsrEngine.debugIsHotwordEcho('我在用同声听译功能。'), isFalse);
      expect(
        OnnxAsrEngine.debugIsHotwordEchoPartial('我在用同声听译功能。'),
        isFalse,
      );
    });

    test('12-17 17:46 截图：「同声听译了么」连写复读要拦住（整句 + 流式）', () {
      // 真机截图原文：一条气泡里「同声听译了么?」重复十几遍，旧的整句判据
      // （词表顺序 3 连 / 整句被热词吃完）都被多出来的「了么」打断。
      final repeated = '同声听译了么？' * 12;
      expect(OnnxAsrEngine.debugIsHotwordEcho(repeated), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEcho('同声听译了么？同声听译了么？'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEcho('同传听译了么，同传听译了么，同传听译了么'), isTrue);
      // 说不带残字也要拦（同一个热词出现 ≥3 次）
      expect(
        OnnxAsrEngine.debugIsHotwordEcho('同声听译和同声听译还有同声听译'),
        isTrue,
      );
      // 正常问句只说一次「同声听译了么」不能误伤
      expect(OnnxAsrEngine.debugIsHotwordEcho('同声听译了么？'), isFalse);
      expect(OnnxAsrEngine.debugIsHotwordEcho('我在用同声听译功能。'), isFalse);
      // 流式：第二轮刚露头（含「同声听译了么同」这一拍）就压住，不能先闪出来
      for (final t in [
        '同声听译',
        '同声听译了',
        '同声听译了么',
        '同声听译了么同',
        '同声听译了么同声',
        '同声听译了么同声听译了么',
      ]) {
        expect(
          OnnxAsrEngine.debugIsHotwordEchoPartial(t),
          isTrue,
          reason: '应该压住: $t',
        );
      }
    });

    test('12-17 17:51 截图：噪声段只吐一个热词「翻译。」也要丢', () {
      // 整句去标点后等于单个词表词 → 噪声幻觉（词表偏置带出来的）
      for (final t in ['翻译。', '翻译', ' AI。', '同声听译', '会议。', '译了么？']) {
        expect(
          OnnxAsrEngine.debugIsHotwordEcho(t),
          isTrue,
          reason: '单个热词整句应判复读/幻觉: $t',
        );
      }
      // 正常句子包含热词、或整句是别的词 → 不能误伤
      for (final t in ['我在用翻译功能。', '翻译这个会议的文字记录', '你好。', '请翻译这句话']) {
        expect(
          OnnxAsrEngine.debugIsHotwordEcho(t),
          isFalse,
          reason: '正常句不能丢: $t',
        );
      }
    });

    test('流式 partial 复读：刚露头两个热词就压住（09:20 屏幕出现词表 bug）', () {
      // 复读截断常见的形状（一句里连续多个热词/带「热词：」前缀/带语气词）
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('热词：译了么'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('译了么、同传听译'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('呃，同传听译，面对面，翻译'), isTrue);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('呃，同传听译'), isTrue);
      // 正常说话（热词被「的/和」等隔开或只出现一个）不能误伤
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('我在用译了么的同传听译功能'), isFalse);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('坤靖和鼎合丰下周在深圳开会'), isFalse);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('今天深圳天气不错'), isFalse);
      expect(OnnxAsrEngine.debugIsHotwordEchoPartial('你的热词是什么？'), isFalse);
    });

    test('词表逐字往外吐时从第一个字就压住，不闪屏（12-16 用户反馈）', () {
      // 复读逐 token 露头：热 → 热词 → 译 → 译了 → 译了么 → 译了么、同传 → …
      // 旧判据要等完整热词/相邻两词才命中，中间的半截词会先被打到屏幕上闪一下。
      for (final t in [
        '热',
        '热词',
        '热词译',
        '译',
        '译了',
        '译了么',
        '译了么、同传',
        '译了么同传',
        '同',
        '呃同传',
        '呃，同传听译',
      ]) {
        expect(
          OnnxAsrEngine.debugIsHotwordEchoPartial(t),
          isTrue,
          reason: '应该压住: $t',
        );
      }
      // 正常句子的 partial 一旦出现词表以外的字就立刻放行，不能整句被吞
      for (final t in ['我', '今天', '会议要开始了', '翻译成英文', '译了么这个软件', '我看']) {
        expect(
          OnnxAsrEngine.debugIsHotwordEchoPartial(t),
          isFalse,
          reason: '不该误伤: $t',
        );
      }
    });
  });

  group('热词 logit 加权（decoder bias 输入）', () {    const ding = 104737, he = 39762, feng = 99638;
    test('已出「鼎」时抬「合」，已出「鼎合」时抬「丰」', () {
      expect(OnnxAsrEngine.debugWeightedHotwordTokens, const [ding, he, feng]);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [ding]), he);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [8, ding]), he);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [ding, he]), feng);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [9, ding, he]), feng);
    });

    test('没命中前缀或已经出完「鼎合丰」时不加权', () {
      expect(OnnxAsrEngine.debugHotwordBiasNext(const []), -1);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [he]), -1);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [ding, feng]), -1);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [ding, he, feng]), -1);
      // 「合」「丰」单独出现不抬：只在词内条件生效，不能把全句的同音字都改掉
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [39762, 99638]), -1);
    });

    test('扩展的 6 个业务热词只在各自词内抬下一个 token', () {
      // 译了么
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [102610]), 34187);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [102610, 34187]), 81596);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [102610, 81596]), -1);
      // 坤靖 / 雅乐 / 用维
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [102954]), 105926);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [71025]), 99350);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [11622]), 99479);
      // AWEI
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [32]), 12457);
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [32, 12457]), 40);
      // 同传听译；末字「译」同时是「译了么」首字，长词优先，不会误抬「了」
      expect(
        OnnxAsrEngine.debugHotwordBiasNext(const [40916, 41683, 49187]),
        102610,
      );
      expect(
        OnnxAsrEngine.debugHotwordBiasNext(const [40916, 41683, 49187, 102610]),
        34187,
      );
      // 「鼎峥」未加入：同首字会抢掉「鼎合丰」的「鼎→合」偏置
      expect(OnnxAsrEngine.debugHotwordBiasNext(const [104737, 118114]), -1);
    });
  });

  group('文本级专名纠偏（P0）', () {
    test('高频同音错词对按整词纠正', () {
      expect(
        OnnxAsrEngine.debugCorrectText('我在用你了么的同声听译功能。'),
        '我在用译了么的同声听译功能。',
      );
      expect(
        OnnxAsrEngine.debugCorrectText('请打开译文门，把这段会议录音翻译成文字。'),
        '请打开译了么，把这段会议录音翻译成文字。',
      );
      expect(
        OnnxAsrEngine.debugCorrectText('德克是渤海餐厅。'),
        '德克士渤海餐厅。',
      );
      expect(
        OnnxAsrEngine.debugCorrectText('我一直知道克林是怎么样的人。'),
        '我一直知道柯林是怎么样的人。',
      );
    });

    test('P2 领域词典补录', () {
      expect(
        OnnxAsrEngine.debugCorrectText('你去地点暑时一迪斯出现了。'),
        '你去地检署时伊迪丝出现了。',
      );
      expect(OnnxAsrEngine.debugCorrectText('心柔诚。'), '星游城。');
      expect(
        OnnxAsrEngine.debugCorrectText('应该能火出华伦。'),
        '应该能抹除刮痕。',
      );
      expect(OnnxAsrEngine.debugCorrectText('地检署。'), '地检署。');
    });

    test('不误伤：只替换整词，不做单字/子串替换', () {
      const cases = <String>[
        '这段文字的译文已经出来了',
        '你好了吗',
        '克林顿总统',
        '今天的会议要开始了',
      ];
      for (final t in cases) {
        expect(OnnxAsrEngine.debugCorrectText(t), t, reason: '不该改: $t');
      }
    });
  });

  group('实例侧：开关 / 强制语种 / 截断', () {
    test('默认开启，且只对强制语种生效', () {
      final engine = OnnxAsrEngine();
      addTearDown(engine.resetContext);
      engine.setContext(const [1, 2, 3]);
      expect(engine.contextTokens, 3);
      expect(engine.debugContextForPrompt(srcLang: 'zh'), const [1, 2, 3]);
      // 认不出的语种 → 不接力（forced == false）
      expect(engine.debugContextForPrompt(srcLang: 'xx'), isEmpty);
    });

    test('最多 20 个 token，取末尾（要的是刚说完的半句）', () {
      final engine = OnnxAsrEngine();
      addTearDown(engine.resetContext);
      engine.setContext(List<int>.generate(35, (i) => i));
      final used = engine.debugContextForPrompt(srcLang: 'zh');
      expect(used.length, OnnxAsrEngine.maxContextTokens);
      expect(used.first, 15); // 35 - 20，前面 15 个被丢掉
      expect(used.last, 34);
    });

    test('开关关掉后即使有历史也不进 prompt', () {
      final engine = OnnxAsrEngine();
      addTearDown(engine.resetContext);
      engine.setContext(const [4, 5]);
      final was = OnnxAsrEngine.contextPromptEnabled;
      OnnxAsrEngine.contextPromptEnabled = false;
      addTearDown(() => OnnxAsrEngine.contextPromptEnabled = was);
      expect(engine.debugContextForPrompt(srcLang: 'zh'), isEmpty);
    });

    test('resetContext 清空 —— 新会话不能继承上一场的话题', () {
      final engine = OnnxAsrEngine();
      engine.setContext(const [9, 9, 9]);
      engine.resetContext();
      expect(engine.contextTokens, 0);
      expect(engine.debugContextForPrompt(srcLang: 'zh'), isEmpty);
    });

    test('setContext 覆盖而不是追加（只接力最近一句）', () {
      final engine = OnnxAsrEngine();
      addTearDown(engine.resetContext);
      engine.setContext(const [1, 2]);
      engine.setContext(const [3]);
      expect(engine.contextTokens, 1);
      expect(engine.debugContextForPrompt(srcLang: 'zh'), const [3]);
    });
  });

  group('复读摘除', () {
    test('原样复读 → 摘掉前缀', () {
      const ctx = [11, 22, 33];
      expect(
        OnnxAsrEngine.debugStripContextPrefix(const [11, 22, 33, 44, 55], ctx),
        const [44, 55],
      );
    });

    test('错一个 token 就整段保留 —— 用户真的重复自己的话不能被吃掉', () {
      const ctx = [11, 22, 33];
      expect(
        OnnxAsrEngine.debugStripContextPrefix(const [11, 22, 99, 44], ctx),
        const [11, 22, 99, 44],
      );
    });

    test('生成结果比上下文还短时不摘（还没成型，别提前裁）', () {
      const ctx = [11, 22, 33];
      expect(OnnxAsrEngine.debugStripContextPrefix(const [11, 22], ctx), const [
        11,
        22,
      ]);
    });

    test('没有上下文时不摘任何东西', () {
      expect(
        OnnxAsrEngine.debugStripContextPrefix(const [1, 2, 3], const []),
        const [1, 2, 3],
      );
    });
  });

  group('上下文全等 → 无上下文重解（12-16 重复说同一句）', () {
    test('输出与上下文逐 token 全等 = 需重解（真重复 vs 模型复读无法只靠文本区分）', () {
      expect(
        OnnxAsrEngine.debugIsFullContextRepeat(
          const [11, 22, 33],
          const [11, 22, 33],
        ),
        isTrue,
      );
    });

    test('差一个 token / 长度不同 / 无上下文 → 不重解', () {
      expect(
        OnnxAsrEngine.debugIsFullContextRepeat(
          const [11, 22, 99],
          const [11, 22, 33],
        ),
        isFalse,
      );
      expect(
        OnnxAsrEngine.debugIsFullContextRepeat(
          const [11, 22],
          const [11, 22, 33],
        ),
        isFalse,
      );
      expect(
        OnnxAsrEngine.debugIsFullContextRepeat(
          const [11, 22, 33, 44],
          const [11, 22, 33],
        ),
        isFalse,
      );
      expect(
        OnnxAsrEngine.debugIsFullContextRepeat(const [11], const []),
        isFalse,
      );
    });
  });

  group('短尾段不接上下文（12-15 A01 漏「碰面」）', () {
    test('0.5s 尾段不接上下文，避免复读摘除吞掉句尾词', () {
      expect(OnnxAsrEngine.useContextForSegment(8000), isFalse);
    });

    test('1s 及以上的正常段照常接上下文', () {
      expect(OnnxAsrEngine.useContextForSegment(16000), isTrue);
      expect(OnnxAsrEngine.useContextForSegment(43000), isTrue);
    });
  });

  group('正文 token 边界', () {
    test('强制语种：<asr_text> 之前的内容跳过', () {
      expect(
        OnnxAsrEngine.debugBodyIdsOf(const [151704, 70, 71], forced: true),
        const [70, 71],
      );
    });

    test('没强制语种：模型自己吐的 language Y 不算正文', () {
      // 否则「language Thai」会被当成上下文存进去，下一句先验直接串语种。
      expect(
        OnnxAsrEngine.debugBodyIdsOf(const [
          11528,
          26392,
          151704,
          70,
        ], forced: false),
        const [70],
      );
    });

    test('退化输出（没有 <asr_text> 标记）时不给上下文', () {
      expect(
        OnnxAsrEngine.debugBodyIdsOf(const [70, 71], forced: false),
        isEmpty,
      );
    });

    test('结束符与 language 控制 token 不进上下文', () {
      expect(
        OnnxAsrEngine.debugBodyIdsOf(const [
          151704,
          70,
          11528,
          151645,
        ], forced: true),
        const [70],
      );
    });
  });
}
