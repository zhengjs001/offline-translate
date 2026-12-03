import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/features/listen/listen_speak.dart';

/// 受控的假 TTS：每次发声都挂起，直到测试主动放行。
class _FakeSpeaker {
  final List<String> said = [];
  final List<Completer<void>> _gates = [];

  Future<void> call(String text, String lang) {
    said.add('$lang:$text');
    final c = Completer<void>();
    _gates.add(c);
    return c.future;
  }

  /// 放行最早那句还没放行的。
  void release() {
    final open = _gates.where((g) => !g.isCompleted).toList();
    if (open.isNotEmpty) open.first.complete();
  }

  void releaseAll() {
    for (final g in _gates) {
      if (!g.isCompleted) g.complete();
    }
  }
}

void main() {
  test('两句背靠背提交时，后一句覆盖还没念的那句', () async {
    final fake = _FakeSpeaker();
    final q = ListenSpeak(fake.call);

    q.submit('第一句', 'zh');
    await Future<void>.delayed(Duration.zero);
    expect(fake.said, ['zh:第一句'], reason: '第一句应该已经开始念');

    q.submit('第二句', 'zh');
    q.submit('第三句', 'zh');
    expect(fake.said.length, 1, reason: '前一句还在念，不该并行发声');

    fake.release();
    await Future<void>.delayed(Duration.zero);
    expect(
      fake.said,
      ['zh:第一句', 'zh:第三句'],
      reason: '中间的「第二句」被覆盖，念完当前这句直接跳最新的',
    );

    fake.releaseAll();
  });

  test('念完之后再提交能重新起播', () async {
    final fake = _FakeSpeaker();
    final q = ListenSpeak(fake.call);

    q.submit('甲', 'zh');
    await Future<void>.delayed(Duration.zero);
    fake.release();
    await Future<void>.delayed(Duration.zero);
    expect(q.busy, isFalse);

    q.submit('乙', 'en');
    await Future<void>.delayed(Duration.zero);
    expect(fake.said, ['zh:甲', 'en:乙']);
    fake.releaseAll();
  });

  test('空串与占位破折号不播', () async {
    final fake = _FakeSpeaker();
    final q = ListenSpeak(fake.call);

    q.submit('', 'zh');
    q.submit('   ', 'zh');
    q.submit('—', 'zh');
    await Future<void>.delayed(Duration.zero);

    expect(fake.said, isEmpty);
    expect(q.busy, isFalse);
  });

  test('单句合成失败不卡住后面几句', () async {
    var n = 0;
    final q = ListenSpeak((text, lang) async {
      n++;
      if (n == 1) throw StateError('资源包缺失');
    });

    q.submit('会失败的一句', 'zh');
    await Future<void>.delayed(Duration.zero);
    q.submit('后面的一句', 'zh');
    await Future<void>.delayed(Duration.zero);

    expect(n, 2, reason: '异常应该被吃掉，drain 继续取下一句');
  });

  test('clear 只丢掉待播的那句，正在念的不受影响', () async {
    final fake = _FakeSpeaker();
    final q = ListenSpeak(fake.call);

    q.submit('正在念', 'zh');
    await Future<void>.delayed(Duration.zero);
    q.submit('还没念', 'zh');
    q.clear();

    fake.release();
    await Future<void>.delayed(Duration.zero);

    expect(fake.said, ['zh:正在念'], reason: 'clear 之后不该再把「还没念」补上');
    expect(q.hasPending, isFalse);
    fake.releaseAll();
  });
}
