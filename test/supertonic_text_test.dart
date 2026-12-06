import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/supertonic_text.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_router.dart';

/// Supertonic 文本侧回归。
///
/// 期望值全部来自**官方 Python `UnicodeProcessor` 的实测输出**，不是手推的 ——
/// 重音字符会被 NFKD 拆成「基字母 + 组合符号」，在源码里看不见，只有对拍才能
/// 确认拆对了。ids 层面已另外用 20 条语料与 Python 逐 id 比对过（20/20 一致），
/// 这里守住的是不依赖模型文件的那一层。
void main() {
  group('文本清洗（与官方 _preprocess_text 逐字符一致）', () {
    test('西语重音被 NFKD 拆开', () {
      // estás → esta + U+0301；少拆一步，这两个字符在码点表里都是 -1（未训练）。
      expect(
        SupertonicText.preprocess('Hola, mucho gusto. ¿Cómo estás hoy?', 'es'),
        '<es>Hola, mucho gusto. ¿Co\u0301mo esta\u0301s hoy?</es>',
      );
    });

    test('法语：破折号变连字符、撇号归一、重音拆开', () {
      // 原文是 U+2019（右单引号）和 U+2014（em dash）。
      expect(
        SupertonicText.preprocess("C'est très intéressant — l'été à Paris.", 'fr'),
        "<fr>C'est tre\u0300s inte\u0301ressant - l'e\u0301te\u0301 a\u0300 Paris.</fr>",
      );
    });

    test('没有句末标点就补句号', () {
      expect(
        SupertonicText.preprocess('no ending punctuation here', 'en'),
        '<en>no ending punctuation here.</en>',
      );
    });

    test('emoji 与装饰符号被删除', () {
      // 😀 U+1F600、🎉 U+1F389 在 emoji 区间；© 和 ♥ 走「特殊符号」那条。
      expect(
        SupertonicText.preprocess('Emoji 😀🎉 test and symbol © ♥ here.', 'en'),
        '<en>Emoji test and symbol here.</en>',
      );
    });

    test('多余空格压缩成一个', () {
      expect(
        SupertonicText.preprocess('  Hello   world  ', 'en'),
        '<en>Hello world.</en>',
      );
    });

    test('数字与百分号原样保留', () {
      expect(
        SupertonicText.preprocess(r'It costs $12.50 (about 30% off), right?', 'en'),
        r'<en>It costs $12.50 (about 30% off), right?</en>',
      );
    });

    test('日文句号算句末标点，不补英文句号', () {
      // 不断言整串：NFKD 会把浊音「で」拆成「て」+ U+3099，源码里看不出来。
      // 这里只守「不再补一个英文句号」和「标签贴合」两件事。
      final s = SupertonicText.preprocess('今日はいい天気ですね。', 'ja');
      expect(s.startsWith('<ja>'), isTrue);
      expect(s.endsWith('。</ja>'), isTrue, reason: '「。」本身就是句末标点');
      expect(s.contains('</ja>.'), isFalse, reason: '补了英文句号会被念成停顿加一声噪音');
    });

    test('语种标签紧贴正文，中间没有空格', () {
      final s = SupertonicText.preprocess('hello', 'de');
      expect(s.startsWith('<de>'), isTrue);
      expect(s.endsWith('</de>'), isTrue);
      expect(s.contains('> '), isFalse);
    });
  });

  group('分块', () {
    test('长文本按句末标点切，每段不超过上限', () {
      final s = List.filled(40, 'This is a sentence.').join(' ');
      final parts = SupertonicText.chunk(s, 300);
      expect(parts.length, greaterThan(1));
      for (final p in parts) {
        expect(p.length, lessThanOrEqualTo(300), reason: '超长段会让 latent 峰值失控');
      }
      // 切分不能丢字：拼回去（空白归一）应与原文一致。
      expect(
        parts.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim(),
        s.replaceAll(RegExp(r'\s+'), ' ').trim(),
      );
    });

    test('无标点的超长串按长度硬切，拼回等于原文', () {
      final s = 'a' * 700;
      final parts = SupertonicText.chunk(s, 300);
      expect(parts.join(), s);
      expect(parts.every((p) => p.length <= 300), isTrue);
    });

    test('短句原样返回一段', () {
      expect(SupertonicText.chunk('Hola.', 300), ['Hola.']);
    });

    test('空串返回空表', () {
      expect(SupertonicText.chunk('   ', 300), isEmpty);
    });

    test('无空格的长日文串在句号处硬切，不劈开句子', () {
      // 日语没有空格，断句全靠「。」；硬切必须落在句号后，否则前后两段
      // 各少半个音节，听起来像卡带。
      final s = List.filled(30, '今日はいい天気ですね。').join();
      final parts = SupertonicText.chunk(s, 120);
      expect(parts.length, greaterThan(1));
      expect(parts.every((p) => p.length <= 120), isTrue);
      expect(parts.every((p) => p.endsWith('。')), isTrue);
      expect(parts.join(), s);
    });

    test('小数不会被句点切开', () {
      // `12.50` 若被切成 `12.` / `50`，会念成「十二点」+「五十」。
      final parts = SupertonicText.chunk('It costs 12.50 dollars. Fine.', 300);
      expect(parts.single.contains('12.50'), isTrue);
    });
  });

  group('语种集合', () {
    test('文本模块与路由表必须是同一份 31 种', () {
      // 两处漂移的后果：路由放行了语种，但标签不被模型接受，
      // 合成阶段才抛 Invalid language，UI 只能显示「播报失败」。
      expect(SupertonicText.langs, kSupertonicLangs);
      expect(SupertonicText.langs.length, 31);
    });

    test('不含中文（走 MOSS）与波斯语（未验证）', () {
      expect(SupertonicText.langs.contains('zh'), isFalse);
      expect(SupertonicText.langs.contains('fa'), isFalse);
    });
  });
}
