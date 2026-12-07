import Flutter
import UIKit

/// 插件入口：注册所有原生通道。
///
/// **通道名必须与安卓逐字一致**（`KunjingAiPlugin.kt:58-61`），Dart 侧只认字符串：
///
/// | 通道 | 安卓实现 | iOS 实现 | 状态 |
/// |---|---|---|---|
/// | `kunjingai/system` | `KunjingAiPlugin.onMethodCall` | `SystemBridge` | M1 已实现 |
/// | `kunjingai/bg` | `ModelDownloadService` | `BgBridge` + `BgSession` | M2 / M2b 已实现（见下） |
/// | `kunjingai/mic` | `MicCaptureService` | `MicBridge` | 待 M3 |
/// | `kunjingai/melo` | `MeloTtsBridge` | `MeloBridge` | 待 M4 |
///
/// 未实现的通道**先不注册**，而不是注册一个永远返回错误的空壳：
/// 注册了会让自检页误报「已注册 4 个」，排障时把人带到沟里。
///
/// `bg` 在 iOS 上**语义与安卓不同**：安卓是前台服务（切后台还能整夜下），
/// iOS 只有 `beginBackgroundTask` 的几十秒宽限，到点系统就挂起进程。差别与
/// 原因写在 `BgBridge.swift` 的文件头 —— 验收时别按安卓的预期套。
public class KunjingAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    DiagLog.bootstrap()
    SystemBridge.register(messenger: messenger)
    BgBridge.register(messenger: messenger)

    // M2b：后台下载会话必须在启动早期就建好 —— 系统把事件交还 App 时（冷启动），
    // 只会找「用同一个 identifier 建过的会话」，建晚了这次事件就丢了。
    _ = BgSession.shared
    BgAppDelegateHook.install()
  }
}
