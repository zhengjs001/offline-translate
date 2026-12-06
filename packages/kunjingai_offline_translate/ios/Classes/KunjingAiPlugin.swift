import Flutter
import UIKit

/// 插件入口：注册所有原生通道。
///
/// **通道名必须与安卓逐字一致**（`KunjingAiPlugin.kt:58-61`），Dart 侧只认字符串：
///
/// | 通道 | 安卓实现 | iOS 实现 | 状态 |
/// |---|---|---|---|
/// | `kunjingai/system` | `KunjingAiPlugin.onMethodCall` | `SystemBridge` | M1 已实现 |
/// | `kunjingai/bg` | `ModelDownloadService` | `BgBridge` | 待 M2 |
/// | `kunjingai/mic` | `MicCaptureService` | `MicBridge` | 待 M3 |
/// | `kunjingai/melo` | `MeloTtsBridge` | `MeloBridge` | 待 M4 |
///
/// 未实现的通道**先不注册**，而不是注册一个永远返回错误的空壳：
/// 注册了会让自检页误报「已注册 4 个」，排障时把人带到沟里。
public class KunjingAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    DiagLog.bootstrap()
    SystemBridge.register(messenger: messenger)
  }
}
