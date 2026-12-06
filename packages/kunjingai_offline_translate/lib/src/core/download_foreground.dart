import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 下载保活：把进程从 cached 提到 foreground service 优先级。
///
/// 背景：App 一进后台，Android 就把进程降级成 cached。12 起系统直接**冻结**
/// cached 进程（Cached Apps Freezer），CPU 全线停摆 —— Dart isolate 里的
/// `HttpClient` 读不到任何字节，表现就是「切到别的应用，下载不动了」。国产
/// ROM 还会额外切后台网络。前台服务是唯一正解：它把优先级提到 adj≈200，
/// 既不被冻结，也不受后台网络策略限制。
///
/// **iOS 做不到同样的事**：`beginBackgroundTask` 只给几十秒宽限，到点系统就挂起
/// 进程，`HttpClient` 全停。真正能「整夜下完」只有 `URLSession` 后台会话
/// （由系统守护进程接管），那需要把下载搬到原生，是独立一项（M2b）。
/// 所以 iOS 上这里只是「尽力而为」：短包切出去能下完，长的会在宽限到点时停住，
/// 回前台由 `ModelDownloader` 的 Range 续传接着下。验收别按安卓的预期套。
///
/// 这里只做「桥 + 节流」，具体通知由原生侧绘制（Android `ModelDownloadService`，
/// iOS `BgBridge`）。桌面端 / 测试环境没有这个通道，全部静默跳过。
class DownloadForeground {
  static const _channel = MethodChannel('kunjingai/bg');

  /// 用户点通知里那条「已下载完成」时不回首页、直接落回资源页。
  ///
  /// 用静态回调而不是走路由表：通知是原生侧发起的入口，拿不到 BuildContext，
  /// 只能由 App 根组件注册一个「怎么导航」的钩子进来。
  static void Function(String route)? onOpenRoute;

  /// 服务是否已拉起。首次 `start` 失败（如 Android 12 后台启动限制）时为 false，
  /// 后续每次 sync 会重试 —— 但下次重试至少要等一个节流窗口。
  static bool _running = false;

  static String _lastText = '';
  static int _lastPct = -1;
  static DateTime? _lastPush;

  /// 仅测试用：让 [supported] 在桌面宿主上也为真，以便验证节流与通道契约。
  ///
  /// 测试跑在 Windows 上，`Platform.isAndroid` 恒为 false，不打开这个开关
  /// `sync` 会直接 return，整段逻辑一行都测不到。
  @visibleForTesting
  static bool debugForceSupported = false;

  /// 仅测试用：归零内部状态，避免用例之间互相污染节流计数。
  @visibleForTesting
  static void debugReset() {
    _running = false;
    _lastText = '';
    _lastPct = -1;
    _lastPush = null;
    debugForceSupported = false;
    onOpenRoute = null;
  }

  /// 只有移动端有原生实现；其余平台直接空转，避免调用不存在的通道。
  ///
  /// iOS 的 `bg` 是弱化版（宽限而非前台服务），但**通道契约一致**，
  /// 所以这里不必分支 —— 强弱差异由原生侧吸收，调用方语义不变。
  static bool get supported => debugForceSupported || Platform.isAndroid || Platform.isIOS;

  /// 注册「点通知回某个页面」的通道监听。
  ///
  /// 原生侧两处会推：冷启动与热启动。安卓是启动 intent（`configureFlutterEngine`
  /// 读 extra / `onNewIntent`），iOS 是 `UNUserNotificationCenterDelegate` 的
  /// `didReceive`。两处都走同一条 [MethodChannel] 反调，Dart 侧只需要一个处理函数。
  ///
  /// 注意**两端发来的路由串不一样**：安卓 `"resources"`、iOS `"/s-resources"`。
  /// 归一化在宿主（`_openRouteFromNotice`）里做，SDK 不替宿主猜路由语义。
  static void installRouteChannel() {
    if (!supported) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'openRoute') return null;
      final route = (call.arguments as Map?)?['route'] as String?;
      if (route != null && route.isNotEmpty) onOpenRoute?.call(route);
      return null;
    });
    // 冷启动：点通知把 App 从死里拉起来时，系统回调在 Dart 装好 handler 之前
    // 就送到了，所以原生侧先存着，这里主动取一次。
    _channel.invokeMethod<String>('takePendingRoute').then((route) {
      if (route != null && route.isNotEmpty) onOpenRoute?.call(route);
    }).catchError((Object _) {});
  }

  /// 推送一次状态。[done] / [total] 为字节数，`total <= 0` 时通知显示不确定态。
  ///
  /// 调用方每收一个网络 chunk 就会调一次（可能一秒几十次），所以必须节流：
  /// 文案变化立即推，否则 800ms 一次。原生的 `NotificationManager.notify`
  /// 是跨进程 IPC，高频调用会明显拖慢下载线程。
  static Future<void> sync({
    required String text,
    int done = -1,
    int total = -1,
  }) async {
    if (!supported) return;

    final pct = (total > 0 && done >= 0) ? (done * 100) ~/ total : -1;
    final now = DateTime.now();
    final changed = text != _lastText || pct != _lastPct;
    final stale = _lastPush == null ||
        now.difference(_lastPush!) >= const Duration(milliseconds: 800);
    if (!changed && !stale) return;

    _lastText = text;
    _lastPct = pct;
    _lastPush = now;

    final args = {'text': text, 'done': done, 'total': total};
    try {
      if (_running) {
        await _channel.invokeMethod<void>('update', args);
      } else {
        final ok = await _channel.invokeMethod<bool>('start', args);
        _running = ok ?? false;
      }
    } catch (_) {
      // 通道不可用（桌面端 / 单测 / 引擎未注册）不该影响下载本身。
      _running = false;
    }
  }

  /// 下载全部结束（完成 / 失败 / 暂停 / 取消）时收掉通知与服务。
  static Future<void> stop() async {
    if (!supported || !_running) return;
    _running = false;
    _lastText = '';
    _lastPct = -1;
    _lastPush = null;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  /// 全部下好了：通知**不撤**，换成「已下载完成」留在通知栏，点击回资源页。
  ///
  /// 为什么不像 [stop] 那样直接撤：App 内已经不做任何可见指示了（用户定的），
  /// 通知栏是唯一出口。后台安静下完、回来才发现好了，用户会怀疑它到底有没有
  /// 在跑。留一条完成态通知，点一下就能回到资源页看结果。
  static Future<void> finish(String text) async {
    if (!supported) return;
    _running = false;
    _lastText = '';
    _lastPct = -1;
    _lastPush = null;
    try {
      await _channel.invokeMethod<void>('finish', {'text': text});
    } catch (_) {
      // 完成态推不出去不算致命，至少别留一条卡住的进度通知。
      try {
        await _channel.invokeMethod<void>('stop');
      } catch (_) {}
    }
  }
}
