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
final class BtBridge: NSObject {
  static let channelName = "yileme/bt"

  private let channel: FlutterMethodChannel

  /// 上次"激活会话再读路由"的时间。首页一次刷新里 `status` 与 `audioOut` 会各问一次，
  /// 不节流就是连续两次激活，会把正在播的 TTS 掐断。
  private var lastBoost = Date.distantPast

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
        result(!self.routedPorts(includeCar: true).isEmpty)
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
    let ports = routedPorts(includeCar: false)
    // 优先认无线耳机：同一条路由里可能出现"耳机 + USB"两个口，报无线那个更有意义。
    let wireless = ports.first { port in
      port.portType == .bluetoothA2DP
        || port.portType == .bluetoothHFP
        || port.portType == .bluetoothLE
    }
    let active = wireless ?? ports.first

    var map: [String: Any] = [
      // iPhone 都有蓝牙，这里恒 true；不填 false 是因为 false 会让首页整块入口消失。
      "supported": true,
      // iOS 查不到蓝牙开关状态，恒 true：宁可让用户去系统页看，也不要误报"蓝牙已关闭"。
      "enabled": true,
      // 无需运行时权限，恒 true；false 会让 ensurePermission 白等 8 秒。
      "permission": true,
      "connected": active != nil,
      "battery": -1,
    ]
    if let name = active?.portName, !name.isEmpty {
      map["name"] = name
    }
    // "mac" 故意不填：iOS 不向第三方暴露蓝牙地址，Dart 侧缺失即 null。
    return map
  }

  /// 当前路由里的外接输出口。
  ///
  /// - Parameter includeCar: 车机 / AirPlay 算不算"有外接输出"。
  ///   自动播报（怕外放被麦克风录进去）要算上，所以 `audioOut` 传 true；
  ///   首页"已连接设备"只认耳机，传 false，免得显示成"客厅的电视"。
  private func routedPorts(includeCar: Bool) -> [AVAudioSessionPortDescription] {
    let session = AVAudioSession.sharedInstance()
    let direct = filter(session.currentRoute.outputs, includeCar: includeCar)
    if !direct.isEmpty { return direct }

    // 会话没激活时 currentRoute 有时只报内置扬声器，读不到真实路由。
    // 短暂激活再读一次，读完立刻归还焦点，不影响其他 App 的音乐。
    // 1 秒内只做一次：手机放桌上没插耳机时，首页每次重建都会走到这里。
    guard Date().timeIntervalSince(lastBoost) > 1 else { return [] }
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
      // 拿不到就按"没有外接"处理：门控会拦住听译，比误判成"戴了耳机"安全。
      return []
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
