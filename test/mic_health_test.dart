import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/features/listen/mic_health.dart';

/// 录音流健康判断（回归）：
/// 蓝牙耳机把 AudioRecord 弄死之后，插件既不报错也不结束流，只能靠
/// 「多久没数据」发现。这几个判据错了，就会出现「界面还在录、但永远不出字」。
void main() {
  const health = MicHealth();
  final t0 = DateTime(2026, 12, 4, 9, 30, 0);

  group('isDead', () {
    test('从没收到过数据时不算死', () {
      // 刚开流的一瞬间 lastPcmAt 为空，如果判死会每次开始录音都白重建一次。
      expect(health.isDead(null, t0), isFalse);
    });

    test('2 秒没数据还算活着（调度抖动 / 短暂断点）', () {
      expect(health.isDead(t0, t0.add(const Duration(seconds: 2))), isFalse);
    });

    test('3 秒整就判死（默认阈值）', () {
      expect(health.isDead(t0, t0.add(const Duration(seconds: 3))), isTrue);
    });

    test('更久当然也是死', () {
      expect(health.isDead(t0, t0.add(const Duration(minutes: 2))), isTrue);
    });

    test('阈值可调：长一点不会误杀正常停顿', () {
      const lax = MicHealth(silenceLimit: Duration(seconds: 8));
      expect(lax.isDead(t0, t0.add(const Duration(seconds: 5))), isFalse);
    });

    test('临时收紧到 1.5 秒：播报刚结束的那几秒能更早发现断流', () {
      // 12-14 真机现场：播报结束后约 6.6 s 断流，按 3 s 阈值拖到 9.7 s 才重建，
      // 中间那 3 秒用户说的话全丢。窗口内传 1.5 s 就能提前一轮发现。
      const fast = Duration(milliseconds: 1500);
      expect(
        health.isDead(t0, t0.add(const Duration(milliseconds: 1400)), limit: fast),
        isFalse, // 正常语音是 20~100 ms 一块，1.4 s 没数据还不该动
      );
      expect(
        health.isDead(t0, t0.add(const Duration(milliseconds: 1500)), limit: fast),
        isTrue,
      );
    });

    test('不给 limit 时仍走默认 3 秒 —— 收紧必须显式传入', () {
      expect(health.isDead(t0, t0.add(const Duration(milliseconds: 1500))), isFalse);
    });
  });

  group('advanced（resume 之后时间戳有没有前进）', () {
    test('时间戳前进了 = 真的有音频', () {
      expect(
        health.advanced(t0, t0.add(const Duration(milliseconds: 200))),
        isTrue,
      );
    });

    test('时间戳没动 = resume 是假成功，必须重建流', () {
      expect(health.advanced(t0, t0), isFalse);
    });

    test('任一端为空都判 false（还没数据可证明活着）', () {
      expect(health.advanced(null, t0), isFalse);
      expect(health.advanced(t0, null), isFalse);
    });
  });

  group('stalled（这一跳定时器有没有被解码堵住）', () {
    test('准点到达 = 观测有效，可以正常判死', () {
      expect(health.stalled(t0, t0), isFalse);
    });

    test('抖动 300ms 以内仍算准点', () {
      expect(
        health.stalled(t0, t0.add(const Duration(milliseconds: 300))),
        isFalse,
      );
    });

    test('迟到 2 秒 = 主 isolate 被占住过，这一跳不下判断', () {
      // 这是「麦克风已重连」在最不该出现的时候弹出的根因：ASR 推理同步跑在
      // 主 isolate 上，解完一句时定时器和积压的 PCM 事件一起到，先到的是
      // 定时器 → 时间戳还是旧的 → 好流被判死 → 白重建一次、丢半句话。
      expect(
        health.stalled(t0, t0.add(const Duration(seconds: 2))),
        isTrue,
      );
    });
  });

  group('shouldForget（历史失败要不要清零）', () {
    test('从没重建过：没什么可清', () {
      expect(health.shouldForget(0, null, t0), isFalse);
    });

    test('刚重建完 5 秒：还在观察期，次数要留着', () {
      expect(
        health.shouldForget(2, t0, t0.add(const Duration(seconds: 5))),
        isFalse,
      );
    });

    test('重建后音频稳定 20 秒以上：清零，别累加成终身三次', () {
      // 这是「用着用着突然停在已暂停」的根因修复点：一场长会话里零散的
      // 几次抖动不该互相累加，只要中间恢复出正常音频就该重新记账。
      expect(
        health.shouldForget(3, t0, t0.add(const Duration(seconds: 25))),
        isTrue,
      );
    });

    test('没有重建时间戳就不清（没法判断稳定性）', () {
      expect(health.shouldForget(2, null, t0), isFalse);
    });
  });

  group('canRebuild', () {
    test('前三次允许自动重建', () {
      expect(health.canRebuild(0), isTrue);
      expect(health.canRebuild(2), isTrue);
    });

    test('第四次起放弃，改为明说断开', () {
      expect(health.canRebuild(3), isFalse);
      expect(health.canRebuild(4), isFalse);
    });
  });

  group('diedImmediately（首开即断）', () {
    // 实测：页面重建后第一次开麦，流在 3~4 ms 内就 onDone。这条判定把它和
    // 「用着用着没了」分开处理 —— 前者重开就好、不占预算，后者才要计数。
    test('3ms 就结束 → 首开即断', () {
      final opened = t0;
      expect(
        health.diedImmediately(opened, opened.add(const Duration(milliseconds: 3))),
        isTrue,
      );
    });

    test('恰好 500ms 不算（边界留给真流）', () {
      final opened = t0;
      expect(
        health.diedImmediately(opened, opened.add(const Duration(milliseconds: 500))),
        isFalse,
      );
    });

    test('活过 2 秒再断 → 正常中断，走计数路径', () {
      final opened = t0;
      expect(
        health.diedImmediately(opened, opened.add(const Duration(seconds: 2))),
        isFalse,
      );
    });

    test('没有开流时刻（文件模式 / 还没开过）→ 不判首开即断', () {
      expect(health.diedImmediately(null, t0), isFalse);
    });
  });
}
