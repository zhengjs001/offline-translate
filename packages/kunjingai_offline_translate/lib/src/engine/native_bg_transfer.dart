import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 一条后台下载事件（原生 → Dart）。
class NativeFileEvent {
  final String id;
  final int done;
  final int total;

  /// `running` / `done` / `failed`
  final String state;
  final String error;

  const NativeFileEvent({
    required this.id,
    required this.done,
    required this.total,
    required this.state,
    required this.error,
  });

  /// 终态：Dart 侧可以据此结束等待、去校验与落盘。
  bool get terminal => state == 'done' || state == 'failed';

  @override
  String toString() => 'NativeFileEvent($id, $state, $done/$total, $error)';
}

/// iOS 后台传输：把「一个 URL → 一个落盘文件」交给系统的后台会话。
///
/// 为什么要独立一个类而不是塞进 `DownloadForeground`：那个类只负责
/// 「保活 + 通知」，与字节流无关；这个类负责真正的传输，且只在 iOS 存在。
/// 混在一起会让安卓侧凭空多出一个用不到的依赖。
///
/// **两个通道**：
///   * `kunjingai/bg`（调用方向：Dart → 原生）——`bgEnqueue` / `bgCancel` / `bgState`；
///   * `kunjingai/bg/events`（回调方向：原生 → Dart）——每个文件的进度与终态。
///
/// 为什么不复用 `kunjingai/bg` 做回调：那条通道已经被
/// `DownloadForeground.installRouteChannel` 装了 handler，一个通道只能有一个
/// handler，再装就把「点通知回资源页」顶掉了。
class NativeBgTransfer {
  static const channelName = 'kunjingai/bg';
  static const eventsName = 'kunjingai/bg/events';

  /// 安卓侧走系统 `DownloadManager`（L3）。
  ///
  /// **2026-12-12 打开**。原来默认关闭，因为换传输层会同时改掉这些语义：落盘位置
  /// （系统目录 → 完成后搬运）、进度来源（逐 chunk → 500ms 轮询）、失败重试
  /// （我们自己退避 → 系统自己重试）。现在开是因为**不开就满足不了 24 小时需求**：
  /// 前 6 小时靠 `dataSync` 前台服务扛得住，之后配额触顶、进程被冻结，Dart 写的
  /// 重试与 `NetworkCallback` 全都不再跑；`DownloadManager` 活在系统进程，
  /// 不受配额与进程存活影响，断网自动等、恢复自动续、被杀也能自己下完。
  ///
  /// 关闭时安卓仍是原来的 `HttpClient` + Range 续传（配合 L1/L2 能扛前台抖动、
  /// 回前台续传、网络恢复自动续，但跨不过 6 小时那条线）。
  ///
  /// 宿主要回退可写：`NativeBgTransfer.androidEnabled = false;`（必须在
  /// `KunjingAiTranslateKit` 装配之前设）。
  static bool androidEnabled = true;

  /// iOS 有后台会话实现；安卓在 [androidEnabled] 打开后用 `DownloadManager`。
  /// 桌面 / 测试都走原来的 `HttpClient`。
  static bool get available =>
      !kIsWeb &&
      (Platform.isIOS || (Platform.isAndroid && androidEnabled));

  /// 原生侧认的文件标识：`<包 id>|<包内相对路径>`。
  ///
  /// **必须稳定**：这个串跟着 `taskDescription` 进系统，App 被杀重启后原生靠它
  /// 把回调对回文件。所以不要掺时间戳 / 随机数 / 会话号。
  ///
  /// 用 `|` 分隔而不是 `/`：包内路径本身就带 `/`，拆不回来。
  static String fileId(String taskId, String path) => '$taskId|$path';

  final MethodChannel _channel;
  final MethodChannel _events;
  final StreamController<NativeFileEvent> _ctrl =
      StreamController<NativeFileEvent>.broadcast();
  final Map<String, Completer<NativeFileEvent>> _waiters = {};
  bool _installed = false;

  NativeBgTransfer({MethodChannel? channel, MethodChannel? events})
      : _channel = channel ?? const MethodChannel(channelName),
        _events = events ?? const MethodChannel(eventsName);

  Stream<NativeFileEvent> get events => _ctrl.stream;

  /// 装回调监听。**只装一次**：重复 `setMethodCallHandler` 会丢掉前一个。
  void install() {
    if (_installed) return;
    _installed = true;
    _events.setMethodCallHandler((call) async {
      if (call.method != 'file') return null;
      final a = call.arguments as Map?;
      if (a == null) return null;
      final e = _parse(a);
      if (e == null) return null;
      // 引擎被 dispose 之后原生还可能再推几条（在途任务不会因为 Dart 销毁就停），
      // 往已关闭的 controller 上加会抛 StateError 到通道里。
      if (_ctrl.isClosed) return null;
      _ctrl.add(e);
      if (e.terminal) _resolve(e);
      return null;
    });
  }

  /// 预约某个文件的结果。
  ///
  /// **必须在 `enqueue` 之前调**：原生可能在下完的同一毫秒就发事件，
  /// 先发后收会让这个 Future 永远等不到（表现为「下载完成了但界面卡在 99%」）。
  Completer<NativeFileEvent> expect(String id) {
    // 顺手兜一手「装监听」：漏装的话事件全丢，表现是下载永远卡在 0%，
    // 而且不报错 —— 这种静默失败不值得依赖调用方的自觉。
    install();
    final c = Completer<NativeFileEvent>();
    _waiters[id] = c;
    return c;
  }

  Future<Map<String, dynamic>> enqueue(List<Map<String, String>> files) async {
    final r = await _channel.invokeMethod<Map>('bgEnqueue', {'files': files});
    return (r ?? const <String, dynamic>{}).cast<String, dynamic>();
  }

  /// 取消。传 [ids] 只停这些文件，不传（或空）全停。
  ///
  /// 为什么要能按 id 停：用户可能只暂停其中一个包，别的包还在后台下，
  /// 一刀切会把它们的进度一起废掉。
  Future<void> cancel({List<String>? ids}) async {
    try {
      await _channel.invokeMethod<void>('bgCancel', {'ids': ids ?? const <String>[]});
    } catch (_) {
      // 通道不可用不该让「取消」失败。
    }
  }

  /// 暂停：让原生**先保住已下字节**再停系统任务，回 `{nid: 保留字节数}`。
  ///
  /// 与 [cancel] 的差别是语义级的：`cancel` 会 `manager.remove` 并把文件删掉，
  /// 暂停不能删 —— 系统没有「暂停但保留文件」的 API，能留字节的只有我们自己
  /// 拷出来的那份前缀，续传时按 `Range: bytes=<前缀>-` 只取后半段。
  ///
  /// iOS / 桌面没有这个通道，走 catch 回空表（那边本来就由 `BgSession` 管恢复）。
  Future<Map<String, int>> pause({List<String>? ids}) async {
    try {
      final r = await _channel.invokeMethod<Map>(
        'bgPause',
        {'ids': ids ?? const <String>[]},
      );
      final out = <String, int>{};
      (r ?? const <dynamic, dynamic>{}).forEach((k, v) {
        final n = (v as num?)?.toInt() ?? 0;
        if (n > 0) out['$k'] = n;
      });
      return out;
    } catch (_) {
      return const <String, int>{};
    }
  }

  /// 把原生保留的前缀搬到 Dart 指定的分片路径（`nid → 目标路径`）。
  ///
  /// 用途：`DownloadManager` **不吃自定义 `Range` 头**，续传得走 Dart 的
  /// `HttpClient`（它按 `Range` 真续）。前缀在原生临时目录里、路径又是 nid 的
  /// MD5，这套规则不该由 Dart 复制，所以让原生搬过来并清掉续传记账。
  Future<int> takePrefix(Map<String, String> items) async {
    if (items.isEmpty) return 0;
    try {
      final r = await _channel.invokeMethod<int>(
        'bgTakePrefix',
        {'items': items},
      );
      return r ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 当前还留着前缀的 nid → 字节数（冷启动后也能取到，落盘在原生 prefs 里）。
  Future<Map<String, int>> offsets() async {
    try {
      final r = await _channel.invokeMethod<Map>('bgOffsets');
      final out = <String, int>{};
      (r ?? const <dynamic, dynamic>{}).forEach((k, v) {
        final n = (v as num?)?.toInt() ?? 0;
        if (n > 0) out['$k'] = n;
      });
      return out;
    } catch (_) {
      return const <String, int>{};
    }
  }

  /// 拉一次原生真值。回前台 / 冷启动对账用 —— 后台期间 Dart 被冻住，
  /// 它自己记的字节数一定落后，只有原生知道真实进度。
  Future<Map<String, dynamic>> snapshot() async {
    final r = await _channel.invokeMethod<Map>('bgState');
    return (r ?? const <String, dynamic>{}).cast<String, dynamic>();
  }

  /// 用快照补齐还没等到的事件。
  ///
  /// 场景：App 在后台被冻住时原生下完了，事件推不过来（Dart 不跑）；
  /// 回前台后靠这次快照把「其实早就完成了」补上，否则任务会永远停在 downloading。
  void drainWaiters(List<dynamic> tasks) {
    for (final raw in tasks) {
      if (raw is! Map) continue;
      final e = _parse(raw);
      if (e == null || !e.terminal) continue;
      _resolve(e);
    }
  }

  void dispose() {
    _waiters.clear();
    // 允许「重建引擎」时重新装 handler：不置回 false 的话，第二次 install()
    // 会直接 return，事件永远进不来（且不报错）。
    _installed = false;
    _events.setMethodCallHandler(null);
    _ctrl.close();
  }

  void _resolve(NativeFileEvent e) {
    final c = _waiters.remove(e.id);
    if (c != null && !c.isCompleted) c.complete(e);
  }

  NativeFileEvent? _parse(Map raw) {
    final id = raw['id'];
    if (id is! String || id.isEmpty) return null;
    return NativeFileEvent(
      id: id,
      done: (raw['done'] as num?)?.toInt() ?? 0,
      total: (raw['total'] as num?)?.toInt() ?? 0,
      state: '${raw['state'] ?? ''}',
      error: '${raw['error'] ?? ''}',
    );
  }
}
