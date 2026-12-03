import 'dart:async';

import 'package:flutter/foundation.dart';

import '../engine/mlkit_engine.dart';
import '../engine/translator_engine.dart';
import 'lang_retry_queue.dart';
import 'network_probe.dart';

/// 单个语种模型的下载状态。
///
/// 与 `PkgStatus` 分开：`PkgStatus` 描述的是 asr / tts / mt 这些**大包**（有
/// 真实字节流、可暂停、可续传）；语种模型是 ML Kit 里「一语种一模型」的
/// 黑盒，既不能暂停也拿不到真实进度，硬套同一套状态只会让两边都别扭。
enum LangDlState {
  /// 未下载，可点「下载」。
  idle,

  /// 已入队，排在别的语种后面。
  queued,

  /// 正在下载（同一时刻只有一个）。
  downloading,

  /// 已落盘。
  done,
}

/// 语种下载过程中对外广播的事件。
///
/// 为什么用事件流而不是回调：队列的生命周期比页面长。页面在时它要弹 toast，
/// 页面不在时必须能安静地丢弃 —— 广播流天然满足，没订阅者就没人收。
sealed class LangDlEvent {
  const LangDlEvent();
}

/// 某个语种下好了。
class LangDlSucceeded extends LangDlEvent {
  final String code;
  const LangDlSucceeded(this.code);
}

/// 某个语种失败了。[outcome] 决定给用户哪一句提示。
class LangDlFailed extends LangDlEvent {
  final String code;
  final ModelDownloadOutcome outcome;
  const LangDlFailed(this.code, this.outcome);
}

/// 一批下载跑完了（正常收尾 / 遇到不可重试失败中止）。
class LangBatchFinished extends LangDlEvent {
  const LangBatchFinished({
    required this.ok,
    required this.failed,
    required this.aborted,
  });

  final int ok;
  final List<String> failed;

  /// true = 因为共因失败（没网 / 没 GMS / 没空间）提前停了整批。
  final bool aborted;
}

/// 语种模型下载协调器：探测、排队、串行执行、失败重试、进度估算。
///
/// **为什么要有这个类**：这些逻辑原来都长在资源页的 State 里，页面一销毁
/// （用户点了返回）整个队列就跟着没了 —— 当前那个语种还会下完（GMS 在自己
/// 进程里跑），但后面排队的语种永远不会开始。用户要的是「返回了、退后台了
/// 也能继续下」，那就必须把队列搬到比页面活得久的地方。
///
/// 挂载点选在 `AppState`：它跟着 App 走，而且重试队列（[LangRetryQueue]）
/// 本来就在那里 —— 主队列和重试队列分开住两个生命周期，迟早会打架。
///
/// 本类不碰 BuildContext、不碰任何 widget：它是纯逻辑，可以直接单测。
class LangDownloadHub {
  LangDownloadHub({
    required this.engine,
    required this.coreDownloading,
    List<Duration>? retryDelays,
  }) {
    retry = LangRetryQueue(delays: retryDelays);
    retry.onChanged = _notify;
    retry.onSettled = _onRetrySettled;
  }

  final TranslatorEngine engine;

  /// 大包（ASR / TTS / MT）此刻是否在收字节。
  ///
  /// 进度估算要拿整机接收流量反推，一旦有大包同时在跑，字节会串号、两个
  /// 进度互相虚高（真机表现：两个都卡在 95%）。所以估之前必须先问这一句。
  final bool Function() coreDownloading;

  /// 状态变化回调（入队 / 开跑 / 结束 / 批量进度）。**兼容旧的单槽用法**，
  /// 新代码请用 [addListener]。
  ///
  /// 单槽是这个类最初的设计缺陷：它同时被两个使用方需要 —— AppState 用它推
  /// 通知栏，资源页用它重绘。页面一绑就把 AppState 顶掉，退出页面再置 null，
  /// 结果语种下载在后台跑时通知栏永远停在第一帧（真机现象：看不到进度，
  /// 以为没在下）。现在两方各走 [addListener]，互不覆盖。
  VoidCallback? onChanged;

  final List<VoidCallback> _listeners = <VoidCallback>[];

  /// 注册状态监听，可以有多个（AppState 推通知栏、页面重绘各一个）。
  void addListener(VoidCallback listener) {
    if (!_listeners.contains(listener)) _listeners.add(listener);
  }

  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  /// 语种自动重试队列。与主队列共用同一份状态来源。
  late final LangRetryQueue retry;

  final Map<String, LangDlState> _state = {};
  final Set<String> _queued = <String>{};
  final List<String> _queue = [];
  String? _active;
  bool _pumping = false;

  bool _probed = false;
  bool _probing = false;
  Future<void>? _probeFuture;
  EngineUnavailableReason? _block;

  bool _batchRunning = false;
  int _batchDone = 0;
  int _batchTotal = 0;

  /// 本次会话里是否有失败（决定收尾通知显示「已完成」还是直接撤掉）。
  bool _sessionFailed = false;

  /// 已经因「没流量」失败过一次的语种：用户再点 = 强制重试，跳过流量判据。
  final Set<String> _forceRetry = {};

  /// 估算进度 0..1；null = 给不出可信数字，UI 走不定量条。
  ///
  /// 用 ValueNotifier 是为了每 500ms 采样时只重建那一根进度条，
  /// 不重建 59 个语种行。
  final ValueNotifier<double?> est = ValueNotifier<double?>(null);

  final StreamController<LangDlEvent> _events =
      StreamController<LangDlEvent>.broadcast();
  Stream<LangDlEvent> get events => _events.stream;

  /// 语种估算分母（ML Kit 单语种模型均值，与卡片「≈30 MB / 语种」一致）。
  static const int pkgBytes = 30 * 1024 * 1024;

  Timer? _rxTimer;
  int _rxLast = 0;
  int _rxSum = 0;
  int _rxStall = 0;

  /// 采样世代号：开始 / 结束自增，让 `await` 途中的旧采样立即失效。
  int _rxGen = 0;

  bool _disposed = false;

  // ---------------------------------------------------------------------------
  // 只读视图
  // ---------------------------------------------------------------------------

  LangDlState stateOf(String code) =>
      _state[code] ?? LangDlState.idle;

  bool isQueued(String code) => _queued.contains(code);

  /// 本地校验发现模型不在了：退回可下载态，让「下载」按钮重新可点。
  ///
  /// ML Kit 的模型落在 GMS 私有目录，App 没有读权限，能做的校验只有重新问
  /// 引擎「还在不在」。不在就退回去 —— 否则按钮停在「检查更新」，唯一的
  /// 自救路径变成让用户去清数据。
  void markMissing(String code) {
    if (_state[code] != LangDlState.done) return;
    _state[code] = LangDlState.idle;
    _notify();
  }

  /// 当前唯一在跑的语种（null = 没在跑）。
  String? get active => _active;

  /// 是否有语种真的在收字节（**不含排队**）。
  ///
  /// 用途：离页拦截已删除，但「下载中」这个判断本身还要给通知栏与测试用。
  bool get hasActive => _active != null;

  /// 队列里还有活儿（含正在跑的那个）。
  bool get busy => _active != null || _queue.isNotEmpty || _pumping;

  bool get probed => _probed;
  bool get probing => _probing;
  EngineUnavailableReason? get blockReason => _block;

  bool get batchRunning => _batchRunning;
  int get batchDone => _batchDone;
  int get batchTotal => _batchTotal;

  /// 本次会话出现过失败（通知栏据此决定显示「已完成」还是安静收掉）。
  bool get sessionFailed => _sessionFailed;

  /// 该语种自动重试排到第几轮（0 = 不在重试）。
  int retryAttemptOf(String code) => retry.attemptOf(code);

  // ---------------------------------------------------------------------------
  // 探测
  // ---------------------------------------------------------------------------

  /// 查各语种模型是否已落盘。
  ///
  /// 只有探测**成功之后**才置位 [probed]：`isAvailable` 走平台通道，设备刚
  /// 重连或 ROM 繁忙时可能返回 false，先置位会让状态永久停在「下载」，
  /// 而模型其实在本机，用户会反复重下。
  ///
  /// 返回 Future 而不是 void：点「一键下载全部」时若首个探测还在飞，必须
  /// 等它落地再算 todo，否则拿到的是「全部 idle」的旧快照，已下过的语种
  /// 会被再下一遍。
  Future<void> probe() {
    if (_probed) return Future<void>.value();
    return _probeFuture ??= _runProbe();
  }

  Future<void> _runProbe() async {
    _probing = true;
    _notify();
    try {
      if (!await engine.isAvailable()) {
        // 把「整台设备不可用」摊开来说：没装 GMS 只能换方案，装了但不应答
        // 还能让用户去更新 Google Play 服务 —— 两者处置完全不同。
        final e = engine;
        _block = e is MlkitTranslatorEngine ? e.blockReason : null;
        return;
      }
      _probed = true;
      _block = null;

      // 59 条不能逐个 await：串行平台调用实测要十几秒，用户盯着满屏「下载」。
      // 也不能全量 Future.wait：59 个通道调用同时在飞时部分 ROM 直接丢回调。
      const batchSize = 8;
      for (var i = 0; i < _probeCodes.length; i += batchSize) {
        if (_disposed) return;
        final slice = _probeCodes.skip(i).take(batchSize);
        final results = await Future.wait(
          slice.map((c) async => MapEntry(c, await engine.isModelDownloaded(c))),
        );
        if (_disposed) return;
        for (final e in results) {
          // 正在下的以本地状态为准：探测结果是那一刻的快照，回写会把
          // 「下载中」打回 idle，按钮错乱。
          if (_state[e.key] == LangDlState.downloading) continue;
          // 探测是权威结果，true / false 都要写：用户可能在系统设置里清过
          // 模型，只写 true 会让状态永远停在「已下载」。
          _state[e.key] = e.value ? LangDlState.done : LangDlState.idle;
        }
        _notify();
      }
    } finally {
      _probing = false;
      _probeFuture = null;
      _notify();
    }
  }

  /// 探测范围由调用方注入（`Languages.available()`）。
  ///
  /// 不让 hub 直接依赖 `Languages`：那样单测就得陪整套语种表跑，59 次通道
  /// 调用一条都省不掉。测试可以只给三个码。
  List<String> _probeCodes = const [];

  /// 设置探测列表（进页面时调一次即可）。
  void setProbeCodes(List<String> codes) {
    if (listEquals(_probeCodes, codes)) return;
    _probeCodes = List<String>.unmodifiable(codes);
    // 语种表变了就得重新探一轮，否则新加的语种永远停在「下载」。
    _probed = false;
  }

  // ---------------------------------------------------------------------------
  // 入队
  // ---------------------------------------------------------------------------

  /// 单点下载一个语种：**入队**，同一时刻只跑一个。
  ///
  /// 为什么必须串行：进度是拿整机接收流量估的（ML Kit 没有进度回调），两个
  /// 语种同时下，字节混在一起、各自虚高，最后两个都卡在 95%。串行还顺带
  /// 避免一次朝 GMS 打多个并发请求（真机出现过日语 / 韩语同时挂「正在下载」）。
  void start(String code) {
    if (_active == code || _queued.contains(code)) return;
    if (_block != null) return;
    // 手动点了：放弃这个语种的自动重试，改由用户主导。
    // 不取消的话会出现「用户点了下载，后台重试计时器同时也在跑」，
    // 两个 downloadModel 撞在 GMS 上，谁都下不来。
    retry.cancel(code);
    _queued.add(code);
    _state[code] = LangDlState.queued;
    _queue.add(code);
    _notify();
    unawaited(_pump());
  }

  /// 批量：把这些码里还没下载的串行跑完。
  ///
  /// 失败的处置分两类：
  ///   - 单语种偶发（stalled / timeout）：跳过继续跑。不能因为第 2 个断流
  ///     就把后面 57 个全废掉，那是早期实现最伤的地方；
  ///   - 共因（noTraffic / 设备级）：整批继续跑只是让用户再看 57 次同样的
  ///     失败，立刻停。
  Future<void> startAll(List<String> codes) async {
    if (_batchRunning) return;
    if (_block != null) return;
    await probe();
    if (_disposed) return;

    final todo = codes.where((c) => stateOf(c) == LangDlState.idle).toList();
    if (todo.isEmpty) {
      _events.add(const LangBatchFinished(ok: 0, failed: [], aborted: false));
      return;
    }

    _batchRunning = true;
    _batchDone = 0;
    _batchTotal = todo.length;
    _notify();

    var aborted = false;
    final failed = <String>[];
    for (final code in todo) {
      if (_disposed || !_batchRunning) break;
      final outcome = await _runOne(code);
      if (_disposed) return;
      if (outcome == ModelDownloadOutcome.success) {
        _state[code] = LangDlState.done;
        _batchDone++;
        _notify();
        continue;
      }
      _state[code] = LangDlState.idle;
      failed.add(code);
      _forceRetry.add(code);
      if (LangRetryQueue.retryable(outcome)) {
        retry.schedule(code, run: () => engine.downloadModel(code));
      }
      if (outcome == ModelDownloadOutcome.noTraffic ||
          !LangRetryQueue.retryable(outcome)) {
        aborted = true;
        break;
      }
    }

    if (_disposed) return;
    _batchRunning = false;
    _notify();
    _events.add(LangBatchFinished(
      ok: _batchDone,
      failed: failed,
      aborted: aborted,
    ));
  }

  /// 停止批量（页面上那个按钮点第二下）。当前正在下的那个停不下来 ——
  /// GMS 在黑盒里跑，没有暂停接口，只能让它自己下完。
  void stopBatch() {
    if (!_batchRunning) return;
    _batchRunning = false;
    _notify();
  }

  // ---------------------------------------------------------------------------
  // 执行
  // ---------------------------------------------------------------------------

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    _notify();
    try {
      while (!_disposed && _queue.isNotEmpty) {
        final code = _queue.removeAt(0);
        _queued.remove(code);
        if (_state[code] == LangDlState.done) continue;
        final outcome = await _runOne(code);
        if (_disposed) return;
        _apply(code, outcome);
      }
    } finally {
      _pumping = false;
      if (!_disposed) _notify();
    }
  }

  /// 真正跑一次：置状态、起流量估算、收尾。
  ///
  /// 单点队列与批量共用这一条，保证两条路径的状态 / 进度 / 通知行为一致。
  Future<ModelDownloadOutcome> _runOne(String code) async {
    // 第二次点同一个语种 = 强制重试（用户已经看过「网络可能不通」的提示）。
    final force = _forceRetry.remove(code);
    _active = code;
    _state[code] = LangDlState.downloading;
    _notify();
    unawaited(_beginRxWatch());
    try {
      return await engine.downloadModel(code, force: force);
    } catch (_) {
      // 引擎自己已经收敛过异常，这里只兜底：当作可重试的慢速失败。
      return ModelDownloadOutcome.timeout;
    } finally {
      _endRxWatch();
      _active = null;
      if (!_disposed) _notify();
    }
  }

  /// 单点下载的结果收尾（批量不走这里：59 个语种会连环弹 toast）。
  void _apply(String code, ModelDownloadOutcome outcome) {
    if (outcome == ModelDownloadOutcome.success) {
      _state[code] = LangDlState.done;
      _notify();
      _events.add(LangDlSucceeded(code));
      return;
    }

    // 失败必须退回可重试态，否则按钮永远卡在「下载中」。
    _state[code] = LangDlState.idle;
    _sessionFailed = true;
    _notify();

    // 「这次运气不好」的失败交给自动重试：30s / 2min / 5min 各试一次。
    // 用户不用再守在这里点第二遍 —— 这正是「有时候下载不到」最实际的解法。
    if (LangRetryQueue.retryable(outcome)) {
      retry.schedule(code, run: () => engine.downloadModel(code));
      _forceRetry.add(code);
    }
    _events.add(LangDlFailed(code, outcome));
  }

  void _onRetrySettled(String code, ModelDownloadOutcome outcome) {
    if (_disposed) return;
    if (outcome == ModelDownloadOutcome.success) {
      // 重试成功：直接置已下载，不必再全量探测一遍。
      _state[code] = LangDlState.done;
      _notify();
      _events.add(LangDlSucceeded(code));
      return;
    }
    _state[code] = LangDlState.idle;
    _sessionFailed = true;
    _notify();
    _events.add(LangDlFailed(code, outcome));
  }

  // ---------------------------------------------------------------------------
  // 进度估算（A+B）
  // ---------------------------------------------------------------------------

  /// ML Kit 的 `downloadModel` 只返回 `Future<bool>`，**没有任何进度回调**，
  /// 中间过程是黑盒。这里用两条腿拼一个「尽量诚实」的进度：
  ///   B：整机接收流量增量 / 单语种包均值 → 有数字的百分比；
  ///   A：估算不成立时退回不定量流动条，**不编数字**。
  Future<void> _beginRxWatch() async {
    est.value = null;
    // 测试环境不起 Timer：fake_async 下 Timer.periodic 不推进，
    // pumpAndSettle 会永久挂起。
    if (NetworkProbe.isTestOverride || _disposed) return;
    final gen = ++_rxGen;
    final base = await NetworkProbe.rxBytes();
    // await 期间下载已结束：不要再建 timer，否则会漏一个永不取消的周期回调。
    if (base == null || _disposed || gen != _rxGen) return;
    _rxLast = base;
    _rxSum = 0;
    _rxStall = 0;
    _rxTimer?.cancel();
    _rxTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      final now = await NetworkProbe.rxBytes();
      if (now == null || _disposed || gen != _rxGen) return;
      final delta = now - _rxLast;
      _rxLast = now;
      if (delta > 0) {
        _rxSum += delta;
        _rxStall = 0;
      } else {
        _rxStall++;
      }
      // 三种情况给不出可信数字，宁可退回不定量条也不编假百分比：
      // ① 大包也在收字节 —— 整机流量串号，两边互相虚高；
      // ② 连续 5s 零增长 —— CDN 卡住或被限速，数字会僵在某个值；
      // ③ 通道读不到值（非 Android / ROM 限制）。
      if (coreDownloading() || _rxStall >= 10) {
        est.value = null;
        return;
      }
      // 封顶 95%：压缩传输、后台噪声都会让累计量偏离解压后体积，
      // 只有真正落盘（isModelDownloaded）才算 100%。
      est.value = (_rxSum / pkgBytes).clamp(0.0, 0.95);
    });
  }

  void _endRxWatch() {
    _rxGen++; // 让还在 await 的采样立刻失效
    _rxTimer?.cancel();
    _rxTimer = null;
    est.value = null;
  }

  // ---------------------------------------------------------------------------

  void _notify() {
    if (_disposed) return;
    onChanged?.call();
    if (_listeners.isEmpty) return;
    // 复制一份再遍历：回调里可能同步 removeListener（页面正好在 dispose）。
    for (final l in List<VoidCallback>.of(_listeners)) {
      l();
    }
  }

  void dispose() {
    _disposed = true;
    _endRxWatch();
    retry.dispose();
    est.dispose();
    _listeners.clear();
    unawaited(_events.close());
    onChanged = null;
  }
}
