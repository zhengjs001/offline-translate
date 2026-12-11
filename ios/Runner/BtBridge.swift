import AVFoundation
import Flutter
import UIKit

/// iOS 侧的 `yileme/bt` 通道。
///
/// Android 用的是 `BluetoothAdapter` + 广播，iOS 没有对等能力：
/// 经典蓝牙（A2DP / HFP）的连接列表不向第三方 App 开放，拿不到 MAC、电量，
/// 也不知道"蓝牙开关"的状态。唯一可靠的信息源是 **当前音频输出路由** ——
/// 用户戴没戴耳机，从 `AVAudioSession.currentRoute.outputs` 看得出来。
///
/// 所以这里的语义和 Android 对齐到"有没有外接音频输出"这一层：
/// 有线 / USB-C / AirPods / 助听器都算"已连接"，MAC 恒为 null、电量恒为 -1。
/// 首页据此显示设备名，门控据此放行听译和面对面。
///
/// ## 「连着没」和「此刻声音走不走外接」是两个概念（2026-12-10 真机修复）
///
/// 原来 `connected` 就等于"当前输出路由里有没有耳机口"。这在实际使用中会误报：
/// 面对面页在 `playAndRecord` 会话下播报时，输出会**合法地**切到听筒（系统发音人
/// 那条路刻意不 setCategory，免得打断录音），那一刻 `currentRoute.outputs` 里就
/// 没有耳机口了 —— 于是"点 English 自动念一句，右上角立刻显示未连接"，而耳机
/// 明明还连着。更糟的是这个假阴性会锁住：`connected=false` 被推给 Dart 之后，
/// 只有等回前台 `refresh()` 才会纠正，期间 `_deviceGate` 会把听译/面对面拦掉。
///
/// 现在拆成两个判据、并且**不许把「读不到」说成「未连接」**：
///   * `connected` = 此刻有外接输出路由 **或** 输入侧挂着耳机类口
///     （`availableInputs` 里有 headsetMic / bluetoothHFP 等，就说明戴着了）；
///   * `audioOut` = 只看此刻真实输出路由（自动播报要不要念，仍按真实路由判）。
///
/// 读数分三态：`[ports]`（读到了，空数组＝确实没插）、`nil`（读不到：节流窗口、
/// 录音中不做 boost、boost 抛异常）。`nil` 时沿用上一次的定义性结论。
final class BtBridge: NSObject {
  static let channelName = "yileme/bt"

  private let channel: FlutterMethodChannel

  /// 上次"激活会话再读路由"的时间。首页一次刷新里 `status` 与 `audioOut` 会各问一次，
  /// 不节流就是连续两次激活，会把正在播的 TTS 掐断。
  private var lastBoost = Date.distantPast

  /// 上一次**定义性**读数（读到了，哪怕是空数组）与上一次输入侧结论。
  ///
  /// 只在读不到（`nil`）时兜底用。没有这层缓存，任何一次节流/异常都会被当成
  /// "耳机拔了"，而错误的 `false` 一旦推给 Dart 就会锁住整个门控。
  private var lastKnownPorts: [AVAudioSessionPortDescription]?
  private var lastKnownInputAttached: Bool?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    super.init()

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "status", "state":
        result(self.snapshot())
      case "audioOut":
        // 读不到（节流 / 录音中）时**当作有外接**：这个开关只决定「听译页自动播报
        // 要不要念」，静音的代价（功能像坏了）比串音的代价（听感差）大。
        // 见 `BtService.hasExternalAudio` 的同一段权衡。
        if let ports = self.readPorts(includeCar: true) {
          result(!ports.isEmpty)
        } else {
          result(true)
        }
      case "openSettings":
        result(self.openSystemBluetooth())
      case "requestPerms":
        // iOS 读音频路由不需要任何权限；CoreBluetooth 那套用不上（拿不到经典蓝牙）。
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 插拔耳机不会主动通知 Dart，只能靠路由变化事件补一次推送。
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(routeDidChange),
      name: AVAudioSession.routeChangeNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - 状态

  /// 组装给 Dart 的快照。字段名必须和 `BtSnapshot.merge` 完全一致。
  private func snapshot() -> [String: Any] {
    // 三态：读到了（可能为空数组）／读不到（nil）。读不到就沿用上次结论。
    let read = readPorts(includeCar: false)
    if let read { lastKnownPorts = read }
    let ports = read ?? lastKnownPorts ?? []

    let inputRead = inputHasHeadset()
    if let inputRead { lastKnownInputAttached = inputRead }
    let inputAttached = inputRead ?? lastKnownInputAttached ?? false

    // 优先认无线耳机：同一条路由里可能出现"耳机 + USB"两个口，报无线那个更有意义。
    let wireless = ports.first { port in
      port.portType == .bluetoothA2DP
        || port.portType == .bluetoothHFP
        || port.portType == .bluetoothLE
    }
    let active = wireless ?? ports.first

    // **两个判据取并集**：此刻有外接输出，或输入侧挂着耳机。后者能覆盖"播报时
    // 路由切到听筒"这个正常状态 —— 那不代表耳机拔了。
    let connected = active != nil || inputAttached

    var map: [String: Any] = [
      // iPhone 都有蓝牙，这里恒 true；不填 false 是因为 false 会让首页整块入口消失。
      "supported": true,
      // iOS 查不到蓝牙开关状态，恒 true：宁可让用户去系统页看，也不要误报"蓝牙已关闭"。
      "enabled": true,
      // 无需运行时权限，恒 true；false 会让 ensurePermission 白等 8 秒。
      "permission": true,
      "connected": connected,
      "battery": -1,
    ]
    // 名字优先用输出口；只在输入侧判定连着时，退到输入口名字（有的耳机只报输入不报输出）。
    if let name = active?.portName, !name.isEmpty {
      map["name"] = name
    } else if let name = inputHeadsetName(), !name.isEmpty {
      map["name"] = name
    }
    // "mac" 故意不填：iOS 不向第三方暴露蓝牙地址，Dart 侧缺失即 null。
    return map
  }

  /// 输入侧有没有耳机类口。返回 `nil` 表示"这个 category 下查不到"（不是"没有"）。
  ///
  /// 为什么这条能代表"戴着"：`availableInputs` 只列**当前可用**的输入，AirPods /
  /// 有线耳机在 `playAndRecord` 下会以 `bluetoothHFP` / `headsetMic` 出现在里面；
  /// 拔掉就消失。所以它在"输出被切到听筒"的时候依然是有效信号。
  ///
  /// category 是 `.playback` 一类纯播放会话时 Apple 直接返回 nil，这种时候只能
  /// 靠输出路由 —— 上层会退化成原来的判据，不会因此判成"没有"。
  private func inputHasHeadset() -> Bool? {
    guard let inputs = AVAudioSession.sharedInstance().availableInputs else { return nil }
    return inputs.contains { isHeadsetInput($0.portType) }
  }

  private func inputHeadsetName() -> String? {
    guard let inputs = AVAudioSession.sharedInstance().availableInputs else { return nil }
    return inputs.first { isHeadsetInput($0.portType) }?.portName
  }

  private func isHeadsetInput(_ type: AVAudioSession.Port) -> Bool {
    switch type {
    case .headsetMic, .bluetoothHFP, .bluetoothLE, .usbAudio, .lineIn:
      return true
    default:
      return false
    }
  }

  /// 当前路由里的外接输出口。**三态**：`nil` 表示读不到，不是"没有"。
  ///
  /// - Parameter includeCar: 车机 / AirPlay 算不算"有外接输出"。
  ///   自动播报（怕外放被麦克风录进去）要算上，所以 `audioOut` 传 true；
  ///   首页"已连接设备"只认耳机，传 false，免得显示成"客厅的电视"。
  private func readPorts(includeCar: Bool) -> [AVAudioSessionPortDescription]? {
    let session = AVAudioSession.sharedInstance()
    let direct = filter(session.currentRoute.outputs, includeCar: includeCar)
    if !direct.isEmpty { return direct }

    // **录音类会话下不做 boost。** boost 会 `setCategory(.playback)` + `setActive(true)`，
    // 在麦克风正开着的时候（听译 / 面对面）等于把正在录的流抢掉：录音会中断、
    // 而且这一抢又触发一次路由切换，反而制造出"未连接"。
    // 这时候返回 nil（读不到），让上层沿用上次结论；输入侧的判据仍然有效，
    // 拔耳机照样能被 `inputHasHeadset()` 捕获。
    if session.category == .playAndRecord || session.category == .record {
      return nil
    }

    // 会话没激活时 currentRoute 有时只报内置扬声器，读不到真实路由。
    // 短暂激活再读一次，读完立刻归还焦点，不影响其他 App 的音乐。
    // 1 秒内只做一次：手机放桌上没插耳机时，首页每次重建都会走到这里。
    //
    // **节流窗口内返回 nil 而不是 []**：原来返回空数组，于是 1 秒内的第二次询问
    // 就被读成"没有外接" —— 一条错误的 false 推给 Dart 之后会锁住门控。
    guard Date().timeIntervalSince(lastBoost) > 1 else { return nil }
    lastBoost = Date()
    let originalCategory = session.category
    let originalOptions = session.categoryOptions
    do {
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      let ports = filter(session.currentRoute.outputs, includeCar: includeCar)
      // 先解除激活再还原 category：激活状态下改 category 会触发一次路由切换事件。
      try? session.setActive(false, options: [.notifyOthersOnDeactivation])
      try? session.setCategory(originalCategory, options: originalOptions)
      return ports
    } catch {
      try? session.setCategory(originalCategory, options: originalOptions)
      // 读不到就返回 nil：**不能**当成"没有外接"。由上层沿用上次结论。
      return nil
    }
  }

  private func filter(
    _ ports: [AVAudioSessionPortDescription],
    includeCar: Bool
  ) -> [AVAudioSessionPortDescription] {
    ports.filter { port in
      switch port.portType {
      case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
           .headphones, .usbAudio, .lineOut:
        return true
      case .carAudio, .airPlay:
        return includeCar
      default:
        return false
      }
    }
  }

  @objc private func routeDidChange() {
    let map = snapshot()
    DispatchQueue.main.async { [weak self] in
      // Dart 侧 BtService._applyRaw 会和旧快照比对，重复推送不会触发重建。
      self?.channel.invokeMethod("state", arguments: map)
    }
  }

  // MARK: - 跳系统设置

  /// 打开系统蓝牙页。
  ///
  /// iOS 没有公开的"蓝牙设置"入口，`App-Prefs:root=Bluetooth` 是私有 scheme：
  /// TestFlight 与内测可用，上架审核有被判风险。所以做成"先试私有、失败退到
  /// 本应用设置页（`openSettingsURLString`，合规）"，并且只在用户点击时触发，
  /// 不写进 `LSApplicationQueriesSchemes`（写了等于向审核声明在用私有 API）。
  private func openSystemBluetooth() -> Bool {
    guard let bluetooth = URL(string: "App-Prefs:root=Bluetooth") else {
      return false
    }
    UIApplication.shared.open(bluetooth, options: [:]) { [weak self] opened in
      guard !opened, let settings = URL(string: UIApplication.openSettingsURLString) else {
        return
      }
      self?.open(settings)
    }
    return true
  }

  private func open(_ url: URL) {
    UIApplication.shared.open(url, options: [:], completionHandler: nil)
  }
}
