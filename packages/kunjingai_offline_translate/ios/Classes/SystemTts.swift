import AVFoundation
import Flutter

/// iOS 侧的系统 TTS 后备通道 `kunjingai/systts`。
///
/// **为什么需要**：4 GB 机型（iPhone 12 报 3683 MB，闸门 = 3683 × 0.46 ≈ 1694 MB）
/// 上，语音页里 ASR（约 830 MB）+ MT int4（约 633 MB）已经在册，总计约 1580 MB；
/// Supertonic 的 400 MB 放不进去，内存闸门只能拒建会话 —— 界面就只剩文字。
/// 系统发音人跑在系统进程里，对本进程**零内存成本**，用它兜底，用户至少听得到。
///
/// 与神经网络 TTS 的分工：内存够就用 Supertonic / Kokoro（自然、可调语速），
/// 放不下才走这里。音色是系统发音人（英文 Samantha/Ava、中文婷婷），韵律差一档，
/// 但首字延迟几乎为零，也不占内存。
///
/// **不要在这里 setCategory**：`record_darwin` 已经把会话设成 `playAndRecord`，
/// 再设一次会打断正在录的流（原因见 `tts_service.dart` 里 `_applyAudioContext`
/// 的注释）。`AVSpeechSynthesizer` 沿用现有会话即可。
public final class SystemTtsBridge: NSObject, AVSpeechSynthesizerDelegate {
  private static let channelName = "kunjingai/systts"

  /// 必须强引用：`AVSpeechSynthesizer.delegate` 是 weak，没人持有就会被释放，
  /// 表现是「能出声，但 `onDone` 永远不回来」，气泡一直转圈。
  private static var shared: SystemTtsBridge?

  private let channel: FlutterMethodChannel
  private let synth = AVSpeechSynthesizer()

  /// 每次 speak 递增，回调时带回 Dart。Dart 侧据此丢弃过期事件：
  /// 用户连点两句时，前一句的 `didCancel` 会晚到，不能拿它清掉后一句的状态。
  private var generation = 0

  public static func register(messenger: FlutterBinaryMessenger) {
    let bridge = SystemTtsBridge(messenger: messenger)
    shared = bridge
    bridge.synth.delegate = bridge
    bridge.channel.setMethodCallHandler { [weak bridge] call, result in
      guard let bridge else {
        result(FlutterMethodNotImplemented)
        return
      }
      bridge.handle(call, result)
    }
  }

  private init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    super.init()
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "available":
      result(true)
    case "voices":
      // **只返回本机已安装的发音人**（含用户在 设置 › 辅助功能 里下过的
      // 增强音质）。Apple 没有「该语言存在但还没下载」的查询接口，所以
      // 调用方只能按实测结果给 UI 贴标签，不许硬编码语种名单 —— 硬编码
      // 要么随 iOS 版本漂移，要么在一台没装泰语的机器上撒谎。
      let langs = Set(AVSpeechSynthesisVoice.speechVoices().map { $0.language.lowercased() })
      result(langs.sorted())
    case "speak":
      let text = (args["text"] as? String) ?? ""
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        result(0)
        return
      }
      let lang = (args["lang"] as? String) ?? "en"
      let rate = (args["rate"] as? Double) ?? 0.5
      generation += 1
      if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
      let u = AVSpeechUtterance(string: text)
      // 拿不到该语种的发音人时**不要**往下走：`voice = nil` 的语义是「用
      // 系统默认音色」，也就是拿中文/英文音色去念越南语、希腊语，用户听到
      // 一串四不像的怪音会判定「模型坏了」，比没声音更难排查。
      // 回 -1 让 Dart 侧降级成「仅文字」并给一句明确文案（`noVoice`）。
      guard let v = Self.voice(for: lang) else {
        result(-1)
        return
      }
      u.voice = v
      // iOS 的 rate 是 0~1 的抽象值（默认 0.5），不是字/分钟。
      u.rate = Float(max(0.15, min(0.9, rate)))
      synth.speak(u)
      result(generation)
    case "stop":
      generation += 1
      if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func speechSynthesizer(_ s: AVSpeechSynthesizer,
                                didFinish utterance: AVSpeechUtterance) {
    notifyDone(cancelled: false)
  }

  public func speechSynthesizer(_ s: AVSpeechSynthesizer,
                                didCancel utterance: AVSpeechUtterance) {
    notifyDone(cancelled: true)
  }

  private func notifyDone(cancelled: Bool) {
    channel.invokeMethod("onDone", arguments: ["gen": generation, "cancelled": cancelled])
  }

  /// 按语言挑发音人：先试完整 BCP-47（`en-US`），再退化到语言前缀（`en` → `en-*`）。
  ///
  /// 不能只按前缀硬找：`AVSpeechSynthesisVoice(language:)` 内部有系统偏好，
  /// 用户装过增强音质（Siri 音色）时它会给那个，比列表里第一个好听得多。
  private static func voice(for lang: String) -> AVSpeechSynthesisVoice? {
    if let exact = AVSpeechSynthesisVoice(language: lang) { return exact }
    let base = lang.lowercased().split(separator: "-").first.map(String.init) ?? lang.lowercased()
    if let byBase = AVSpeechSynthesisVoice(language: base) { return byBase }
    return AVSpeechSynthesisVoice.speechVoices().first {
      $0.language.lowercased().hasPrefix(base)
    }
  }
}
