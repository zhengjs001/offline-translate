import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_service.dart';

/// `TtsService.detectLang` 是纯函数，不碰引擎实例。
///
/// 原来这几条挂在 `tts_g2p_test.dart` 里，Kokoro 退役后 G2P 整套下线，
/// 语言识别的覆盖接过来单独放。
void main() {
  group('语言识别', () {
    test('按脚本分中日印，拉丁系默认英语', () {
      expect(TtsService.detectLang('你好'), 'zh');
      expect(TtsService.detectLang('こんにちは'), 'ja');
      expect(TtsService.detectLang('नमस्ते'), 'hi');
      expect(TtsService.detectLang('hello'), 'en');
    });
  });
}
