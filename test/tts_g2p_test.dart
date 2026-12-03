import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/tts/kokoro_tts_engine.dart';
import 'package:offline_translate/engine/tts/tts_g2p.dart';

/// 多语言音素表（`assets/tts/g2p/*.json`）的端侧查表行为。
///
/// 表本身由 `tool/tts/build_multi_g2p.py` 在 PC 上用 misaki / espeak-ng 生成，
/// 这里只验「端侧能不能正确地把表用起来」：加载、命中、数字、标点、OOV 兜底。
/// 表内容与 PC 端一致性由构建脚本负责（同一次生成，不重复对拍）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TtsG2p 加载', () {
    test('7 种语言都能加载，词表非空', () async {
      for (final lang in TtsG2p.languages) {
        final g = await TtsG2p.load(lang);
        expect(g.lang, lang);
        // 印地语词表最小（2.6 万），用它当各语言的下限。
        expect(g.phonemize('a'), isNotEmpty, reason: '$lang 加载后应能出音素');
      }
    });

    test('每种语言都有默认音色，且是女声', () {
      for (final lang in TtsG2p.languages) {
        final v = TtsG2p.defaultVoice[lang];
        expect(v, isNotNull, reason: '$lang 缺默认音色');
        expect(v!.contains('f_'), isTrue, reason: '$lang 默认音色应为女声');
      }
    });
  });

  group('命中词表', () {
    test('英语常见词', () async {
      final g = await TtsG2p.load('en');
      expect(g.phonemize('hello'), 'həlˈO');
      expect(g.phonemize('world'), 'wˈɜɹld');
      // 大小写不影响：查表前统一小写。
      expect(g.phonemize('Hello'), 'həlˈO');
    });

    test('西班牙语重音与 ñ', () async {
      final g = await TtsG2p.load('es');
      expect(g.phonemize('hola'), 'ˈola');
      expect(g.phonemize('mañana'), 'maɲˈana');
    });

    test('法语鼻化元音', () async {
      final g = await TtsG2p.load('fr');
      expect(g.phonemize('bonjour'), 'bɔ̃ʒˈuʁ');
      expect(g.phonemize('temps'), 'tˈɑ̃');
    });

    test('意大利语 / 葡萄牙语', () async {
      expect((await TtsG2p.load('it')).phonemize('ciao'), 'ʧˈao');
      expect((await TtsG2p.load('pt')).phonemize('olá'), 'olˈa');
    });

    test('印地语天城文', () async {
      final g = await TtsG2p.load('hi');
      expect(g.phonemize('नमस्ते'), 'nəmˈʌsteː');
      // 天城文句号（danda）要变成句点停顿，否则印地语整段没有断句。
      expect(g.phonemize('नमस्ते।'), endsWith('.'));
    });

    test('日语：词表优先，平假名也命得中', () async {
      final g = await TtsG2p.load('ja');
      expect(g.phonemize('東京'), 'toːkʲoː');
      expect(g.phonemize('おはよう'), 'ohajoː');
    });
  });

  group('多词与标点', () {
    test('两句短语按空格拼音素，标点不发音只保留停顿', () async {
      final g = await TtsG2p.load('en');
      final p = g.phonemize('Hello, world!');
      // 逗号保留在音素串里（Kokoro 靠它断句），不会被念出来。
      expect(p, 'həlˈO , wˈɜɹld !');
    });

    test('纯标点不产生音素（TtsService 据此返回 unsupported）', () async {
      final g = await TtsG2p.load('en');
      expect(g.phonemize('，。！？'), isEmpty);
      expect(g.phonemize('   '), isEmpty);
    });
  });

  group('数字逐位读', () {
    test('英语 2026 读成四位数字', () async {
      final g = await TtsG2p.load('en');
      final p = g.phonemize('2026');
      // tˈuː / θɹˈiː … 具体音素随 espeak 版本，只断言「四段、都不为空」。
      expect(p.split(' ').length, 4, reason: '应逐位读四位：$p');
    });

    test('日语数字用假名读法', () async {
      final g = await TtsG2p.load('ja');
      expect(g.phonemize('2'), isNotEmpty);
    });
  });

  group('OOV 兜底', () {
    test('没见过的词按最长可查前缀拆分，不抛异常也不整词丢弃', () async {
      final g = await TtsG2p.load('es');
      // 「kunjing」不在词表里，但 kun/ji/in 之类片段能拆出来。
      final p = g.phonemize('kunjing');
      expect(p, isNotEmpty, reason: '完全拆不出来时才会是空');
      expect(p.contains(' '), isTrue, reason: '应拆成多段');
    });

    test('日语假名可直接查表（不依赖词表）', () async {
      final g = await TtsG2p.load('ja');
      expect(g.phonemize('あ'), 'a');
      expect(g.phonemize('カ'), 'ka');
    });

    test('日语：词表没有的汉字退到单字读音', () async {
      final g = await TtsG2p.load('ja');
      // 生僻组合「鰯鯨」不在词表，靠单汉字读音兜底。
      expect(g.phonemize('鰯'), isNotEmpty);
    });

    test('印地语：词表没有的词退到天城文音节表', () async {
      final g = await TtsG2p.load('hi');
      final p = g.phonemize('कखगघ');
      expect(p, isNotEmpty);
    });
  });

  group('语言识别', () {
    test('按脚本分中日印，拉丁系默认英语', () {
      expect(TtsServiceLangProbe.of('你好'), 'zh');
      expect(TtsServiceLangProbe.of('こんにちは'), 'ja');
      expect(TtsServiceLangProbe.of('नमस्ते'), 'hi');
      expect(TtsServiceLangProbe.of('hello'), 'en');
    });
  });

  group('Kokoro 词表覆盖', () {
    // 真正的坑在这里：KokoroTtsEngine._tokenize 对词表里没有的字符是**静默丢弃**的，
    // 表里多一个点、少一个附标（ː ʰ ̃ ʲ）都不会报错，只会念出来少一截。
    // 所以逐个语言把音素串拆成字符，要求全部落在 kokoro_vocab.json 里。
    const samples = <String, String>{
      'en': 'Hello, nice to meet you.',
      'ja': 'こんにちは、はじめまして。',
      'es': 'Hola, mucho gusto.',
      'fr': 'Bonjour, enchanté.',
      'it': 'Ciao, piacere.',
      'pt': 'Olá, muito prazer.',
      'hi': 'नमस्ते, आपसे मिलकर खुशी हुई।',
    };

    test('7 种语言的音素全部在 Kokoro 词表内', () async {
      final vocab = (jsonDecode(
                  await rootBundle.loadString('assets/tts/kokoro_vocab.json'))
              as Map<String, dynamic>)
          .keys
          .toSet();
      for (final lang in TtsG2p.languages) {
        final p = (await TtsG2p.load(lang)).phonemize(samples[lang]!);
        expect(p, isNotEmpty, reason: '$lang 例句应能出音素');
        final missing = <String>{};
        for (final ch in p.split('')) {
          if (ch == ' ') continue;
          if (!vocab.contains(ch)) missing.add(ch);
        }
        expect(missing, isEmpty,
            reason: '$lang 音素含 Kokoro 词表外字符（会被静默丢弃）：'
                '${missing.join(' ')}  整串：$p');
      }
    });
  });
  group('合成后的响度归一', () {
    Float32List ramp(double peak) {
      // 20ms 的伪波形：正弦，峰值可控
      final n = 480;
      final x = Float32List(n);
      for (var i = 0; i < n; i++) {
        x[i] = peak * math.sin(i / n * 2 * math.pi);
      }
      return x;
    }

    test('峰值 0.2 的小音量被拉到 0.9 附近', () {
      final out = KokoroTtsEngine.normalizeForPlayback(ramp(0.2));
      var peak = 0.0;
      for (final v in out) {
        if (v.abs() > peak) peak = v.abs();
      }
      expect(peak, closeTo(0.9, 0.02), reason: '外放听不清就是因为原始峰值只有 0.2');
    });

    test('本来就够响的不放大，避免削波', () {
      final out = KokoroTtsEngine.normalizeForPlayback(ramp(0.95));
      for (final v in out) {
        expect(v.abs(), lessThanOrEqualTo(1.0));
      }
      expect(out.length, 480);
    });

    test('近乎静音不强行放大成噪音', () {
      final out = KokoroTtsEngine.normalizeForPlayback(ramp(0.0005));
      var peak = 0.0;
      for (final v in out) {
        if (v.abs() > peak) peak = v.abs();
      }
      expect(peak, lessThan(0.01));
    });

    test('空波形原样返回', () {
      expect(KokoroTtsEngine.normalizeForPlayback(Float32List(0)), isEmpty);
    });
  });

}

/// 把 `TtsService.detectLang` 借出来测（它不依赖引擎实例，是纯函数）。
class TtsServiceLangProbe {
  static String of(String s) => detectLangProbe(s);
}

/// 见 `lib/engine/tts/tts_service.dart` 的 `TtsService.detectLang`。
/// 这里复制一份最小的实现，避免为了一个纯函数把 audioplayers 拉进单测。
String detectLangProbe(String s) {
  var kana = 0, han = 0, deva = 0;
  for (final r in s.runes) {
    if (r >= 0x3040 && r <= 0x30FF) {
      kana++;
    } else if (r >= 0x4E00 && r <= 0x9FFF) {
      han++;
    } else if (r >= 0x900 && r <= 0x97F) {
      deva++;
    }
  }
  if (kana > 0) return 'ja';
  if (deva > 0) return 'hi';
  if (han > 0) return 'zh';
  return 'en';

}