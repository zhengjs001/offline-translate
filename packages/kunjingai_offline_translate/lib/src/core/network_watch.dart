import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'network_probe.dart';

/// 网络可用性变化监听（L2）。
///
/// **为什么必须有**：安卓上「断网 → 恢复」不会有任何事件通知 Dart。断网那一刻
/// 重试链跑完 31 秒就归位成 `paused`，之后只剩「等用户解锁打开 App」这一条路 ——
/// 而用户要的是「24 小时内反复断网也要下完，人不用一直开着」。
///
/// 为什么不能在 Dart 里轮询：后台 isolate 会被冻结，`Timer.periodic` 根本不推进。
/// 系统回调由原生触发，网络一恢复就能把下载叫起来，这是唯一可行的入口。
///
/// iOS 不走这条路：字节在 `nsurlsessiond` 里，恢复由 `waitsForConnectivity`
/// 与 `BgSession` 的原生重投负责（23 号问题 D）。所以在 iOS 上装它是空转，
/// 调用方会跳过。
class NetworkWatch {
  NetworkWatch._();

  static const MethodChannel _ch = MethodChannel('kunjingai/system');
  static bool _installed = false;

  /// 装机一次。
  ///
  /// [onAvailable] 应当幂等：原生侧在每个 `onCapabilitiesChanged` 都会推 true，
  /// 一秒可能好几次。`resumeInterruptedDownloads()` 天然幂等（真在跑的任务
  /// `start()` 直接 return），所以直接接它就行。
  static void install(void Function() onAvailable) {
    if (_installed) return;
    _installed = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'netChanged' && call.arguments == true) {
        try {
          onAvailable();
        } catch (e) {
          debugPrint('[net] onAvailable 失败：$e');
        }
      }
      return null;
    });
    // **冷启动补一脚**：原生只在「网络从坏变好」时才推 `netChanged`。
    // 而最常见的场景恰恰是「网络一直是好的，只是 App 被杀过」—— 这时回调永远
    // 不会来，任务就停在「上次中断，点继续」，用户不解锁点它就不动。
    // 真机实测（2026-12-12）：`am force-stop` 后重开，界面停在 33%，
    // 系统下载器其实还在跑。所以装完先自己探一次，在线就当场续。
    unawaited(_probeOnce(onAvailable));
  }

  static Future<void> _probeOnce(void Function() onAvailable) async {
    // 给引擎 restore / 对账留出时间：`start()` 会读任务表，太早调用等于空转。
    await Future<void>.delayed(const Duration(milliseconds: 400));
    try {
      // 探测可能返回 null（平台没给答案）：那就当「不知道」，什么都不做。
      if (await NetworkProbe.isOnline() ?? false) onAvailable();
    } catch (_) {
      // 探测失败（平台没给答案）就什么都不做，别拿猜测去触发下载。
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _installed = false;
    _ch.setMethodCallHandler(null);
  }
}
