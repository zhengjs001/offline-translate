import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/engine/tts/zh_g2p.dart';

/// 中文音素化对拍。基线来自 PC 端 misaki（Kokoro 官方前端），
/// 去空格后逐字符比对——分词粒度不同只会影响空格位置，音素本身必须一致。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ZhG2p g2p;

  setUpAll(() async {
    g2p = await ZhG2p.load();
  });

  String strip(String s) => s.replaceAll(' ', '');

  test('常用短句与 PC 端 misaki 一致', () {
    const cases = {
      '欢迎使用离线翻译，这句话是本地合成的。':
          'xwa→ni↗ŋ ʂɨ↓jʊ↘ŋ li↗ɕjɛ↘n fa→ni↘, ꭧɤ↘ʨy↘ xwa↘ ʂɨ↘ pə↓nti↘ xɤ↗ꭧʰə↗ŋ tɤ.',
      '我们明天上午九点在三楼会议室开会。':
          'wo↓mən mi↗ŋtʰjɛ→n ʂa↘ŋu↓ ʨjou↓tjɛ↓n ʦai↘ sa→nlou↗ xwei↘i↘ʂɨ↘ kʰai→xwei↘.',
    };
    for (final e in cases.entries) {
      expect(strip(g2p.phonemize(e.key)), strip(e.value), reason: e.key);
    }
  });

  test('多音字按词选读（银行 / 行走）', () {
    expect(strip(g2p.phonemize('银行')), 'i↗nxa↗ŋ');
    expect(strip(g2p.phonemize('行走')), 'ɕi↗ŋʦou↓');
  });

  test('阿拉伯数字逐位读（对齐 cn2an 的裸数字行为）', () {
    expect(strip(g2p.phonemize('2026')), 'ɚ↘ʨʰjɛ→nli↗ŋɚ↘ʂɨ↗ljou↘');
  });

  test('纯英文被丢弃而不是产生噪音', () {
    expect(g2p.phonemize('hello world'), isEmpty);
  });
}
