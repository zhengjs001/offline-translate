import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/app_state.dart';

/// 逐句译文语言（`HistoryLine.mtLang`）。
///
/// 用户真机反馈：面对面里点右侧那条中文译文上的喇叭，弹出「这句没有可播报的
/// 内容」。根因是播报语言只存了记录级的一对 srcLang/tgtLang，右侧行的译文其实
/// 是源语 —— 中文文本配英文音素表，合成出来是空的。
void main() {
  group('译文语言', () {
    test('右侧行的译文是源语，左侧行是目标语', () {
      const right = HistoryLine(src: 'Good afternoon.', mt: '下午好。', right: true);
      const left = HistoryLine(src: '我在家里开始休息。', mt: 'I started to rest at home.');

      expect(right.langOf(srcLang: 'zh', tgtLang: 'en'), 'zh');
      expect(left.langOf(srcLang: 'zh', tgtLang: 'en'), 'en');
    });

    test('存了 mtLang 就用它：用户中途换过语种也不会串', () {
      const line = HistoryLine(src: 'a', mt: 'b', right: true, mtLang: 'ja');
      expect(line.langOf(srcLang: 'zh', tgtLang: 'en'), 'ja');
    });

    test('语种对换过（en→zh）时旧记录仍按自己的语言播', () {
      const right = HistoryLine(src: '你好', mt: 'Hello', right: true, mtLang: 'en');
      expect(right.langOf(srcLang: 'zh', tgtLang: 'en'), 'en');
    });
  });

  group('存档', () {
    test('mtLang 能落盘再读回来', () {
      const line = HistoryLine(src: 'a', mt: 'b', right: true, mtLang: 'zh');
      final back = HistoryLine.fromJson(line.toJson());
      expect(back.mtLang, 'zh');
      expect(back.right, isTrue);
    });

    test('没有 mtLang 时 JSON 里不写这个键（旧包读新档不炸）', () {
      const line = HistoryLine(src: 'a', mt: 'b');
      expect(line.toJson().containsKey('l'), isFalse);
      expect(HistoryLine.fromJson({'s': 'a', 'm': 'b'}).mtLang, isNull);
    });

    test('未知键不影响解析', () {
      final back = HistoryLine.fromJson({'s': 'a', 'm': 'b', 'r': true, 'l': 'zh', 'x': 1});
      expect(back.src, 'a');
      expect(back.mtLang, 'zh');
    });
  });
}
