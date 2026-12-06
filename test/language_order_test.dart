import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';

/// 语种列表的置顶规则：
///
/// 同传听译 / 面对面 / 文字翻译 / 拍照翻译四个页面的语种弹窗共用
/// [Languages.available]，前 8 条必须是端侧 TTS 能出声的语种，顺序固定为
/// 中→英→日→法→西→葡→意→印。这组用例把这套顺序钉死，防止后续追加语种
/// 时不小心插到前面、把「能读」的语种挤下去。
void main() {
  test('前 8 条就是 TTS 支持的 8 种语言，且顺序符合产品定义', () {
    final top = Languages.available().take(8).map((e) => e.code).toList();
    expect(top, ['zh', 'en', 'ja', 'fr', 'es', 'pt', 'it', 'hi']);
    expect(top, Languages.ttsFirst);
  });

  test('ttsFirst 的每个 code 都在语种表里，且能反查到名字', () {
    for (final code in Languages.ttsFirst) {
      expect(Languages.byCode(code), isNotNull, reason: '缺少语种 $code');
    }
  });

  test('语种表无重复、总数仍是 59', () {
    final codes = Languages.available().map((e) => e.code).toList();
    expect(codes.toSet().length, codes.length, reason: '存在重复语种');
    expect(codes.length, 59);
  });

  test('其余常用语种排在 8 种之后，没有丢', () {
    final codes = Languages.available().map((e) => e.code).toList();
    for (final code in ['ko', 'de', 'ru', 'ar', 'th', 'vi', 'id']) {
      expect(codes.contains(code), isTrue);
      expect(codes.indexOf(code) >= 8, isTrue, reason: '$code 不该进前 8');
    }
    // 中英日法西葡意印之后紧跟韩语，保持「常用」这一段的相对次序。
    expect(codes[8], 'ko');
  });
}
