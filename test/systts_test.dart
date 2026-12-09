import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/system_tts.dart';

/// 系统发音人兜底的两条硬约束：
/// 1. 通道不存在时**必须安静地返回 false**（安卓侧还没实现，桌面/单测更不会有），
///    调用方据此回落成「只显示文字」，不能抛出去把播报链路带崩；
/// 2. 时长估算必须偏长 —— 估短了会在还在念的时候把「正在播报」状态清掉，
///    界面上就是波形闪一下消失、然后声音还在响。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('通道缺失时 isAvailable 返回 false，不抛异常', () async {
    expect(await SystemTts.isAvailable(), isFalse);
  });

  test('通道缺失时 speak 返回 false，不抛异常', () async {
    expect(await SystemTts.speak('hello', lang: 'en'), isFalse);
  });

  test('空文本直接判失败，不打扰原生', () async {
    expect(await SystemTts.speak('   ', lang: 'en'), isFalse);
  });

  test('中文按字数估，英文按字符估，且中文单字更长', () {
    final zh = SystemTts.estimateMs('你好，世界。', 'zh');
    final en = SystemTts.estimateMs('Hello world.', 'en');
    expect(zh, greaterThan(en));
    // 6 个字 ≈ 1.36 s，留出取整误差。
    expect(zh, inInclusiveRange(1200, 1500));
  });

  test('短句有下限、长句有上限（不会因为一句长文把状态挂几十秒）', () {
    expect(SystemTts.estimateMs('好', 'zh'), 600);
    expect(SystemTts.estimateMs('a' * 5000, 'en'), 30000);
  });

  test('语种没写但正文是中文时，按中文估', () {
    final withCode = SystemTts.estimateMs('今天天气不错', 'zh');
    final without = SystemTts.estimateMs('今天天气不错', 'en');
    expect(without, withCode, reason: '正文以中文为主时应按中文节奏估算');
  });
}
