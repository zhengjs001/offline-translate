import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/engine/mlkit_engine.dart';

/// 拍照 OCR 的「源语种 → 识别器」映射，以及「该语种拍不拍得出来」的判定。
///
/// 这组断言挡的是三个真实故障，每一个都**不崩、不报错、只返回空文本**，
/// 从界面上看就是「用户以为自己拍歪了」：
///   1. 五个脚本包只链了拉丁 —— 中文/日韩/天城全空（build 24 之前的状态）；
///   2. 调用恒传 `'cjk'` 不看源语言 —— 日韩天城装了也用不上（改之前的死代码）；
///   3. 天城文枚举按官方拼写写成 `devanagari` —— 编译不过（上游拼的是
///      `devanagiri`，少一个 a），错误信息还会指向一个「看起来不存在」的常量。
void main() {
  group('scriptForLang：源语种 → 脚本识别器', () {
    test('中日韩各走自己的模型，不能互相复用', () {
      // 中文识别器认日文汉字、韩文汉字都能认一部分，所以「复用中文」看起来
      // 也能出字 —— 但假名和谚文全丢。三者有独立模型，必须分开。
      expect(MlkitOcrService.scriptForLang('zh'), TextRecognitionScript.chinese);
      expect(MlkitOcrService.scriptForLang('ja'), TextRecognitionScript.japanese);
      expect(MlkitOcrService.scriptForLang('ko'), TextRecognitionScript.korean);
    });

    test('繁体与粤语共用中文识别器（同一套汉字模型）', () {
      expect(
        MlkitOcrService.scriptForLang('zh-Hant'),
        TextRecognitionScript.chinese,
      );
      expect(
        MlkitOcrService.scriptForLang('zh-hant'),
        TextRecognitionScript.chinese,
      );
      expect(MlkitOcrService.scriptForLang('yue'), TextRecognitionScript.chinese);
    });

    test('天城文三个语种走 devanagiri（注意上游枚举少一个 a）', () {
      for (final code in ['hi', 'mr', 'ne']) {
        expect(
          MlkitOcrService.scriptForLang(code),
          TextRecognitionScript.devanagiri,
          reason: '$code 必须走天城文识别器，落到拉丁就是空',
        );
      }
    });

    test('拉丁语种与无模型语种都回落拉丁', () {
      // 无模型语种（ru/ar/th）也走拉丁：不是「能认」，而是让链路跑完返回空，
      // 由 ocrSupported 在入口处拦住，不在这里制造第二个分支。
      for (final code in ['en', 'fr', 'vi', 'ru', 'ar', 'th']) {
        expect(
          MlkitOcrService.scriptForLang(code),
          TextRecognitionScript.latin,
          reason: '$code 应回落拉丁',
        );
      }
    });

    test('null 与空串走拉丁，不崩', () {
      expect(MlkitOcrService.scriptForLang(null), TextRecognitionScript.latin);
      expect(MlkitOcrService.scriptForLang(''), TextRecognitionScript.latin);
    });
  });

  group('fallbackFor：空结果时的第二套识别器', () {
    test('拉丁与中文互救', () {
      // 中文页拍英文招牌、英文页拍中英混排，是最常见的两种「源语言选错」。
      expect(
        MlkitOcrService.fallbackFor(TextRecognitionScript.latin),
        TextRecognitionScript.chinese,
      );
      expect(
        MlkitOcrService.fallbackFor(TextRecognitionScript.chinese),
        TextRecognitionScript.latin,
      );
    });

    test('日韩天城只回落拉丁，不互相切', () {
      // 假名、谚文、天城字母之间的字形差异比「和拉丁」更大，互相切必然是空，
      // 白付一次识别耗时（拍照到出字的时间会翻倍）。
      for (final s in [
        TextRecognitionScript.japanese,
        TextRecognitionScript.korean,
        TextRecognitionScript.devanagiri,
      ]) {
        expect(MlkitOcrService.fallbackFor(s), TextRecognitionScript.latin);
      }
    });
  });

  group('ocrSupported：拍照入口能不能用', () {
    test('五个脚本覆盖的语种为真', () {
      for (final code in [
        'zh', 'zh-Hant', 'yue', 'ja', 'ko', //
        'en', 'vi', 'hi', 'mr', 'ne',
      ]) {
        expect(Languages.ocrSupported(code), isTrue, reason: '$code 应该能拍照');
      }
    });

    test('没有文字系统模型的语种为假，这就是置灰的依据', () {
      // 引擎根本没有这些文字系统的识别器，换任何配置都做不到。
      for (final code in [
        'ru', 'uk', 'be', 'bg', 'mk', // 西里尔
        'ar', 'fa', 'ur', // 阿拉伯
        'th', 'he', 'el', 'ka', 'bn', 'gu', 'kn', 'ta', 'te',
      ]) {
        expect(Languages.ocrSupported(code), isFalse, reason: '$code 没有 OCR 模型');
      }
    });

    test('Qwen3 独有的非拉丁语种同样为假', () {
      // 切到 Qwen3 后语种表变 119 种，能翻译的语种一下多了很多，但 OCR 的
      // 上限不变 —— 这些必须继续置灰，否则用户会以为「换了引擎就能拍」。
      for (final code in ['my', 'km', 'lo', 'ml', 'si', 'hy', 'yi']) {
        expect(Languages.ocrSupported(code), isFalse, reason: '$code 不能拍照');
      }
    });

    test('Qwen3 独有的拉丁语种为真（能认字，精度未背书）', () {
      for (final code in ['ceb', 'jv', 'su', 'eu', 'nb']) {
        expect(Languages.ocrSupported(code), isTrue, reason: '$code 是拉丁字母');
      }
    });

    test('空串不崩', () {
      expect(Languages.ocrSupported(''), isFalse);
      expect(Languages.ocrSupported('   '), isFalse);
    });

    test('判定与 scriptForLang 不互相矛盾', () {
      // 判成「不支持」的语种，识别器那条路仍必须能走（回落拉丁），
      // 否则入口没拦住时会是异常而不是空结果。
      for (final code in ['ru', 'ar', 'th']) {
        expect(Languages.ocrSupported(code), isFalse);
        expect(MlkitOcrService.scriptForLang(code), TextRecognitionScript.latin);
      }
    });
  });
}
