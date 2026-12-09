import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/features/listen/listen_speak.dart';

/// 受控的假 TTS：每次发声都挂起，直到测试主动放行。
class _FakeSpeaker {
  final List<String> said = [];
  final List<Object?> saidTags = [];
  final List<Completer<void>> _gates = [];

  Future<void> call(String text, String lang, Object? tag) {
    said.add('$lang:$text');
    saidTags.add(tag);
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
    final q = ListenSpeak((text, lang, tag) async {
      n++;
      if (n == 1) throw StateError('资源包缺失');
    });

    q.submit('会失败的一句', 'zh');
    await Future<void>.delayed(Duration.zero);
    q.submit('后面的一句', 'zh');
    await Future<void>.delayed(Duration.zero);

    expect(n, 2, reason: '异常应该被吃掉，drain 继续取下一句');
  });

  test('同一句话连着来两条，各自的 tag 跟着自己那句走', () async {
    final fake = _FakeSpeaker();
    final q = ListenSpeak(fake.call);

    q.submit('我们回家吃饭。', 'zh', 3);
    await Future<void>.delayed(Duration.zero);
    q.submit('我们回家吃饭。', 'zh', 4);
    fake.release();
    await Future<void>.delayed(Duration.zero);

    expect(fake.said, ['zh:我们回家吃饭。', 'zh:我们回家吃饭。'],
        reason: '文本相同也要念两遍（用户确实说了两遍）');
    expect(fake.saidTags, [3, 4],
        reason: 'tag 不能串：否则两条气泡会同时亮成波形');
    fake.releaseAll();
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

  group('超长译文截断（合成太慢会压住下一句的识别）', () {
    test('超过上限只念前面一段，且截在标点上', () async {
      final fake = _FakeSpeaker();
      final q = ListenSpeak(fake.call);

      // 120 字，第 60 字处有句号 —— 应截到句号，而不是硬切在第 100 字。
      final head = '${'很' * 59}。';
      final tail = '然' * 60;
      q.submit('$head$tail', 'zh');
      await Future<void>.delayed(Duration.zero);

      expect(fake.said.single, 'zh:$head',
          reason: '截在句号上，别把词劈成两半');
      fake.releaseAll();
    });

    test('上限以内的句子一个字都不动', () async {
      final fake = _FakeSpeaker();
      final q = ListenSpeak(fake.call);

      final text = '${'好' * 99}。';
      q.submit(text, 'zh');
      await Future<void>.delayed(Duration.zero);

      expect(fake.said.single, 'zh:$text');
      fake.releaseAll();
    });
  });
}
