import 'package:flutter/services.dart';

/// 网络连通性探测（走 `kunjingai/system` 原生通道）。
///
/// 目的只有一个：**点下载前**发现「飞行模式 / 没网」并给出明确提示，别让用户
/// 盯着一个永远停在 0% 的进度条猜。这里只判断设备有没有可用互联网连接，
/// 不保证「魔搭可达」——后者由下载引擎的 failed 态（io / http_*）兜底提示。
///
/// 返回 null 表示「探测不到」（非 Android / 通道异常 / 老 ROM）：调用方必须
/// **放行**，不能因为探测失败就把下载锁死，这与 DeviceProbe.totalRamMb 同一
/// 容错原则。平台通道在 widget 测试里默认无实现，也会走到 null 分支。
class NetworkProbe {
  static const _channel = MethodChannel('kunjingai/system');

  /// 测试可注入假探测（widget 测试跑在 fake_async 下，未 mock 的通道调用
  /// 永不完成，2 秒 timeout 的计时器也不推进，会卡住批量下载用例）。
  static Future<bool?> Function()? _override;
  static set overrideForTest(Future<bool?> Function()? fn) => _override = fn;
  /// 是否被测试注入了假探测（资源页据此跳过下载中的 periodic 轮询，
  /// 否则 fake_async 下 timer 永不 settle，widget 测试全部卡住）。
  static bool get isTestOverride => _override != null;

  static Future<bool?> isOnline() {
    final override = _override;
    if (override != null) return override();
    return _probe();
  }

  static Future<bool?> _probe() async {
    try {
      return await _channel
          .invokeMethod<bool>('online')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// 设备累计接收字节（`TrafficStats.getTotalRxBytes`）。
  ///
  /// 用途：ML Kit 的语种下载**没有任何进度回调**，唯一能反映「真的在下」的
  /// 外部信号就是整机流量。两次采样相减即得下载期间的接收增量。
  ///
  /// 三个必须记住的偏差：
  /// 1. 取的是**整机**接收量，不是本进程 —— 模型由 GMS 下载，按 UID 采永远是 0；
  /// 2. 因此后台别的 App 在下载时会虚高，且多个语种并发时无法归因；
  /// 3. 只能估算，不能当真实进度用（调用方要 clamp 到 95% 等落盘才算完）。
  ///
  /// 返回 null 表示取不到（非 Android / 通道异常），调用方应退化成「不确定态」。
  static Future<int?> rxBytes() async {
    try {
      return await _channel.invokeMethod<int>('rxBytes');
    } catch (_) {
      return null;
    }
  }
}
