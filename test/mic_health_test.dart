import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/features/listen/mic_health.dart';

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
}
