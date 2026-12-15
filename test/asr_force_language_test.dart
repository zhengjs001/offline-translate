import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/onnx_asr_engine.dart';

/// 强制语种（用户真机反馈：设成英语，却说成了泰语）。
///
/// 根因不是「配置」，是**代码**：原来的 prompt 到 `<|im_start|>assistant\n`
/// 就结束了，把「说哪种语言」完全交给模型自己的 LID。LID 在带口音、短句、
/// 噪声下猜错是常态，猜错之后正文就整段变成另一种文字，界面还看不出来
/// （因为 `<asr_text>` 之前的内容本来就被切掉了）。
///
/// 修法是把 `language X<asr_text>` 预填到 assistant 前缀尾部 —— 模型生成的
/// 第一个 token 就是正文，它没有「先猜语言」的机会。这组测试守的就是这条
/// 序列拼得对不对。
void main() {
  group('语种 → token 映射', () {
    test('英语映射到 ĠEnglish(6364)', () {
      expect(OnnxAsrEngine.languageTokenOf('en'), 6364);
    });

    test('泰语映射到 ĠThai(26392)：能强行避开的就是它', () {
      expect(OnnxAsrEngine.languageTokenOf('th'), 26392);
    });

    test('大小写与空白都容忍（界面/存档来源不一致时别静默失效）', () {
      expect(OnnxAsrEngine.languageTokenOf('EN'), 6364);
      expect(OnnxAsrEngine.languageTokenOf(' en '), 6364);
    });

    test('null / 空串 / 认不出的 code 一律不强制', () {
      expect(OnnxAsrEngine.languageTokenOf(null), isNull);
      expect(OnnxAsrEngine.languageTokenOf(''), isNull);
      expect(OnnxAsrEngine.languageTokenOf('   '), isNull);
      expect(OnnxAsrEngine.languageTokenOf('xx'), isNull);
    });

    test('端侧 TTS 那 8 种全都能强制（最常用的这批不能有漏网）', () {
      for (final code in Languages.ttsFirst) {
        expect(OnnxAsrEngine.languageTokenOf(code), isNotNull,
            reason: '$code 没进强制语种表，用户选了它也还是会被猜错');
      }
    });

    test('多 token 语种（粤语 / 马其顿语）明确不强制，而不是拼错的单 token', () {
      // 这两个在 vocab 里不是单 token（ĠCanton + ese），硬拼出来的序列是错的，
      // 宁可交给 LID，也不要用一个错的 id 把整句带偏。
      expect(OnnxAsrEngine.languageTokenOf('mk'), isNull);
      expect(OnnxAsrEngine.languageTokenOf('yue'), isNull);
    });
  });

  group('prompt 拼接', () {
    test('不给源语 = 原样 16 个 token，行为与改动前完全一致', () {
      final base = OnnxAsrEngine.debugPromptIds();
      expect(base.length, 16);
      expect(base.last, 198); // assistant\n 的换行，不能被动过
      expect(base, OnnxAsrEngine.debugPromptIds(srcLang: null));
    });

    test('认出语言就在尾部追加 `language X<asr_text>` 三个 token', () {
      final p = OnnxAsrEngine.debugPromptIds(srcLang: 'en');
      expect(p.length, 19);
      expect(p.sublist(16), [
        OnnxAsrEngine.debugLanguageId, // 11528 = "language"
        6364, // " English"
        OnnxAsrEngine.debugAsrTextId, // <asr_text>
      ]);
    });

    test('追加只发生在尾部，前 16 个 token 一个都不许变', () {
      // 热词（中文）会改 system 段，这里只验证「语种 token 只追加在尾部」这条结构约定。
      final was = OnnxAsrEngine.hotwordPromptEnabled;
      OnnxAsrEngine.hotwordPromptEnabled = false;
      addTearDown(() => OnnxAsrEngine.hotwordPromptEnabled = was);
      final base = OnnxAsrEngine.debugPromptIds();
      for (final code in ['en', 'zh', 'th', 'ja']) {
        final p = OnnxAsrEngine.debugPromptIds(srcLang: code);
        expect(p.sublist(0, base.length), base, reason: '$code 动了前缀');
      }
    });

    test('整段 prompt 只出现一次 `language`，不会双重指定', () {
      for (final code in ['en', 'th', 'zh']) {
        final p = OnnxAsrEngine.debugPromptIds(srcLang: code);
        expect(p.where((e) => e == OnnxAsrEngine.debugLanguageId).length, 1,
            reason: '$code 拼出了两个 language token');
      }
    });

    test('认不出语言时退回原 prompt，不会拼出半截控制序列', () {
      expect(OnnxAsrEngine.debugPromptIds(srcLang: 'xx').length, 16);
      expect(
          OnnxAsrEngine.debugPromptIds(srcLang: 'xx'),
          OnnxAsrEngine.debugPromptIds());
    });
  });

  group('映射表自身的质量', () {
    test('每个 value 都是唯一的（写重了两门语言会悄悄串台）', () {
      final ids = <int>[];
      for (final code in Languages.fallback) {
        final id = OnnxAsrEngine.languageTokenOf(code.code);
        if (id != null) ids.add(id);
      }
      expect(ids.length, ids.toSet().length);
    });

    test('每个 key 都能在界面语种表里找到（不留死条目）', () {
      var mapped = 0;
      for (final l in Languages.fallback) {
        if (OnnxAsrEngine.languageTokenOf(l.code) != null) mapped++;
      }
      // 30 种支持语种里，去掉粤语（界面没有）与马其顿语（非单 token）= 28。
      expect(mapped, 28);
    });

    test('id 都落在正常词表区间，不是 0 / 负数这种占位值', () {
      for (final l in Languages.fallback) {
        final id = OnnxAsrEngine.languageTokenOf(l.code);
        if (id == null) continue;
        expect(id, greaterThan(1000));
        expect(id, lessThan(151936));
      }
    });
  });
}
