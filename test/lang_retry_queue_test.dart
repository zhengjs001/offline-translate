import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/lang_retry_queue.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// 自动重试队列的回归。
///
/// 队列是「有时候下载不到」这条线的主解法，所以它的三条契约都要钉死：
///   1. 只对「这次运气不好」类的失败重试，设备级失败一次就收；
///   2. 退避是拉长的（短间隔会打回同一个坏 CDN 节点，等于没试）；
///   3. 用尽后必须 settled，不能让 UI 永远停在一个「重试中」上。
void main() {
  /// 把退避压到毫秒级：真等 30s / 2min / 5min 没法测。
  List<Duration> fast() => const [
        Duration(milliseconds: 20),
        Duration(milliseconds: 40),
        Duration(milliseconds: 60),
      ];

  /// 等所有退避跑完（三档合计 120ms，留足余量）。
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 400));

  test('全部失败：跑满 3 轮后退队，settled 报最后一次结果', () async {
    final q = LangRetryQueue(delays: fast());
    var calls = 0;
    final settled = <String, ModelDownloadOutcome>{};
    q.onSettled = (code, outcome) => settled[code] = outcome;
    addTearDown(q.dispose);

    q.schedule('ja', run: () async {
      calls++;
      return ModelDownloadOutcome.noTraffic;
    });

    expect(q.isActive('ja'), isTrue, reason: '入队后立刻就是 active');
    expect(q.attemptOf('ja'), 1);

    await settle();

    expect(calls, 3, reason: '三个退避档位对应三次重试');
    expect(settled['ja'], ModelDownloadOutcome.noTraffic);
    expect(q.isActive('ja'), isFalse, reason: '用尽后必须退出队列');
    expect(q.attemptOf('ja'), 0);
  });

  test('某一轮成功就停：不再往后跑，settled 报 success', () async {
    final q = LangRetryQueue(delays: fast());
    var calls = 0;
    final settled = <String, ModelDownloadOutcome>{};
    q.onSettled = (code, outcome) => settled[code] = outcome;
    addTearDown(q.dispose);

    q.schedule('ko', run: () async {
      calls++;
      return calls == 1
          ? ModelDownloadOutcome.stalled
          : ModelDownloadOutcome.success;
    });

    await settle();

    expect(calls, 2, reason: '第二次重试成功后不该再排第三轮');
    expect(settled['ko'], ModelDownloadOutcome.success);
    expect(q.isActive('ko'), isFalse);
  });

  test('设备级失败不进队列：unsupported / noSpace / noGmsHealthy 一次就收', () async {
    // 这三种重试一百次也是同一个结果，排队只会让用户多等七分钟。
    for (final outcome in [
      ModelDownloadOutcome.unsupported,
      ModelDownloadOutcome.noSpace,
      ModelDownloadOutcome.noGmsHealthy,
    ]) {
      expect(LangRetryQueue.retryable(outcome), isFalse, reason: '$outcome 不该重试');
    }
    for (final outcome in [
      ModelDownloadOutcome.noTraffic,
      ModelDownloadOutcome.stalled,
      ModelDownloadOutcome.timeout,
    ]) {
      expect(LangRetryQueue.retryable(outcome), isTrue, reason: '$outcome 应该重试');
    }
  });

  test('手动取消：定时器不再触发', () async {
    final q = LangRetryQueue(delays: fast());
    var calls = 0;
    addTearDown(q.dispose);

    q.schedule('de', run: () async {
      calls++;
      return ModelDownloadOutcome.timeout;
    });
    q.cancel('de');

    await settle();

    expect(calls, 0, reason: '用户已经自己点了下载，后台重试必须让路');
    expect(q.isActive('de'), isFalse);
  });

  test('重复入队不叠加：同一语种只保留一条', () async {
    final q = LangRetryQueue(delays: fast());
    var calls = 0;
    addTearDown(q.dispose);

    Future<ModelDownloadOutcome> run() async {
      calls++;
      return ModelDownloadOutcome.noTraffic;
    }

    q.schedule('fr', run: run);
    q.schedule('fr', run: run);
    q.schedule('fr', run: run);

    await settle();

    expect(calls, 3, reason: '三次 schedule 不该变成九次重试');
  });

  test('重试期间 attemptOf 递增，供 UI 显示「重试中 i/3」', () async {
    final q = LangRetryQueue(delays: fast());
    final seen = <int>{};
    q.onChanged = () => seen.add(q.attemptOf('es'));
    addTearDown(q.dispose);

    q.schedule('es', run: () async => ModelDownloadOutcome.noTraffic);
    await settle();

    expect(seen.contains(1), isTrue);
    expect(seen.contains(3), isTrue);
    expect(q.maxAttempts, 3);
  });
}
