import Flutter
import UIKit

/// 插件入口：注册所有原生通道。
///
/// **通道名必须与安卓逐字一致**（`KunjingAiPlugin.kt` 的 `CH_*` 常量），Dart 侧只认字符串：
///
/// | 通道 | 安卓实现 | iOS 实现 | 状态 |
/// |---|---|---|---|
/// | `kunjingai/system` | `KunjingAiPlugin.onMethodCall` | `SystemBridge` | M1 已实现 |
/// | `kunjingai/bg` | `ModelDownloadService` | `BgBridge` + `BgSession` | M2 / M2b 已实现（见下） |
/// | `kunjingai/mic` | `MicCaptureService` | ——（**故意不做**） | 录音交给 record_darwin |
/// | `kunjingai/systts` | 待实现（安卓侧暂无） | `SystemTtsBridge` | iOS 已实现；内存不足时出声用 |
/// | `kunjingai/melo` | ——（已移除） | ——（**故意不做**） | MeloTTS 退役，中文 TTS 走 Dart 侧 Kokoro |
///
/// 后两个通道在 iOS 上不注册是**设计**而不是欠账：`record_darwin` 2.0.0 已接管
/// `AVAudioSession`（setCategory / setActive / 打断 / 采样率），自己再实现一份只会
/// 互把会话置 inactive；而 TTS 现在是纯 Dart 的 `KokoroTtsEngine`，不需要原生桥。
///
/// 未实现的通道**先不注册**，而不是注册一个永远返回错误的空壳：
/// 注册了会让自检页误报「已注册」，排障时把人带到沟里。
///
/// `bg` 在 iOS 上**语义与安卓不同**：安卓是前台服务（切后台还能整夜下），
/// iOS 只有 `beginBackgroundTask` 的几十秒宽限，到点系统就挂起进程。差别与
/// 原因写在 `BgBridge.swift` 的文件头 —— 验收时别按安卓的预期套。
public class KunjingAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    DiagLog.bootstrap()
    // 排在其他通道前面装：之后任何通道回调里抛的 ObjC 异常都能留下异常名与 reason。
    CrashGuard.install()
    SystemBridge.register(messenger: messenger)
    SystemBridge.installMemWatch()
    BgBridge.register(messenger: messenger)
    // 系统发音人后备（`kunjingai/systts`）：内存闸门拒建 Supertonic / Kokoro 时
    // 用它出声，跑在系统进程，对本进程零内存成本。见 SystemTts.swift 文件头。
    SystemTtsBridge.register(messenger: messenger)

    // M2b：后台下载会话必须在启动早期就建好 —— 系统把事件交还 App 时（冷启动），
    // 只会找「用同一个 identifier 建过的会话」，建晚了这次事件就丢了。
    _ = BgSession.shared
    BgAppDelegateHook.install()
  }
}
