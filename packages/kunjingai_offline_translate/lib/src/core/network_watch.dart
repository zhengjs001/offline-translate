import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
  }

  @visibleForTesting
  static void resetForTest() {
    _installed = false;
    _ch.setMethodCallHandler(null);
  }
}
