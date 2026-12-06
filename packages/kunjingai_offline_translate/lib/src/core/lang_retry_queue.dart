import 'dart:async';

import '../engine/translator_engine.dart';

/// 语种模型的自动重试队列。
///
/// 为什么单独一个类、还要挂在 `AppState` 上，而不是资源页里：
/// 用户点完下载就切走了，页面一销毁，页面里的 Timer 和 Future 全部作废，
/// 重试也就没了。等他回来看到「还是没下好、还得自己再点一次」，
/// 就等于重试这件事根本没做。
///
/// 所以队列的生命周期跟着 App 走。页面只负责两件事：入队、显示进度。
///
/// 类本身不依赖 Flutter，纯 Dart 逻辑，可以直接单测。
class LangRetryQueue {
  /// 退避间隔。
  ///
  /// 不能用 1s / 2s / 4s 那种「逻辑上很优雅」的序列：模型的 CDN 是带节点
  /// 状态的，短间隔重试大概率被路由回同一个坏节点，连试三次等于没试。
  /// 30s 给偶发握手失败，120s 给节点切换，300s 给运营商侧隧道恢复。
  static const List<Duration> defaultDelays = [
    Duration(seconds: 30),
    Duration(seconds: 120),
    Duration(seconds: 300),
  ];

  final List<Duration> delays;

  /// 结果回调：重试成功，或重试用尽。页面用它刷新单条状态。
  void Function(String code, ModelDownloadOutcome outcome)? onSettled;

  /// 队列状态变化（入队 / 开始跑 / 出队），页面用它重绘。
  void Function()? onChanged;

  /// code -> 已排到的轮次（1-based）。
  final Map<String, int> _attempt = {};
  final Map<String, Timer> _timers = {};
  final Set<String> _running = {};

  LangRetryQueue({List<Duration>? delays}) : delays = delays ?? defaultDelays;

  int get maxAttempts => delays.length;

  /// 该语种当前处于「等待重试」或「正在重试」。
  bool isActive(String code) => _attempt.containsKey(code) || _running.contains(code);

  /// 已排到第几轮（0 = 不在重试中）。UI 用它显示「重试中 i/3」。
  int attemptOf(String code) => _attempt[code] ?? 0;

  /// 是否正在执行（区别于「还在等下一次」）。
  bool isRunning(String code) => _running.contains(code);

  /// 入队。
  ///
  /// [run] 必须只依赖引擎、**不碰 BuildContext** —— 它会在页面销毁之后才被
  /// 调用，任何 `setState` / `context.t` 都会炸。
  void schedule(
    String code, {
    required Future<ModelDownloadOutcome> Function() run,
  }) {
    if (isActive(code)) return;
    _enqueue(code, 1, run);
  }

  /// 用户手动点了下载：放弃这个语种的自动重试，交给手动流程。
  void cancel(String code) {
    _timers.remove(code)?.cancel();
    _attempt.remove(code);
    _running.remove(code);
    onChanged?.call();
  }

  void cancelAll() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    _attempt.clear();
    _running.clear();
  }

  void dispose() {
    cancelAll();
    onSettled = null;
    onChanged = null;
  }

  void _enqueue(
    String code,
    int attempt,
    Future<ModelDownloadOutcome> Function() run,
  ) {
    if (attempt > delays.length) return;
    _attempt[code] = attempt;
    _timers.remove(code)?.cancel();
    _timers[code] = Timer(delays[attempt - 1], () => _fire(code, attempt, run));
    onChanged?.call();
  }

  Future<void> _fire(
    String code,
    int attempt,
    Future<ModelDownloadOutcome> Function() run,
  ) async {
    _timers.remove(code)?.cancel();
    // 定时器排队期间被 cancel 掉了。
    if (!_attempt.containsKey(code)) return;

    _running.add(code);
    onChanged?.call();

    ModelDownloadOutcome outcome;
    try {
      outcome = await run();
    } catch (_) {
      // 引擎自己已经把异常收敛过了，这里兜底：当作可重试的慢速失败。
      outcome = ModelDownloadOutcome.timeout;
    }
    _running.remove(code);

    if (outcome == ModelDownloadOutcome.success ||
        !retryable(outcome) ||
        attempt >= delays.length) {
      _attempt.remove(code);
      onChanged?.call();
      onSettled?.call(code, outcome);
      return;
    }
    _enqueue(code, attempt + 1, run);
  }

  /// 只有「这次运气不好」类的失败值得再试。
  ///
  /// 没 GMS、空间不足、语种不支持，重试一百次也是同一个结果，
  /// 只会让用户多等 7 分钟才看到一句「还是不行」。
  ///
  /// 公开出来是因为它同时决定两件事：要不要进重试队列，以及
  /// 「一键下载全部」遇到这个失败时该不该继续往后跑。
  static bool retryable(ModelDownloadOutcome outcome) => switch (outcome) {
        ModelDownloadOutcome.noTraffic ||
        ModelDownloadOutcome.stalled ||
        ModelDownloadOutcome.timeout =>
          true,
        ModelDownloadOutcome.success ||
        ModelDownloadOutcome.noSpace ||
        ModelDownloadOutcome.unsupported ||
        ModelDownloadOutcome.noGmsHealthy =>
          false,
      };
}
