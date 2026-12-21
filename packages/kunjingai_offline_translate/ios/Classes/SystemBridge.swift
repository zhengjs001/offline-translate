import Flutter
import Foundation
import AVFoundation
import Photos
import SystemConfiguration
import UIKit
import Darwin

/// `kunjingai/system` 通道的 iOS 实现。
///
/// 与安卓一一对应（`KunjingAiPlugin.kt:291-303`）：
///
/// | 方法 | 安卓 | iOS |
/// |---|---|---|
/// | `hasGms` | 查 `com.google.android.gms` 包 | **恒 true**：iOS 的 ML Kit 是独立 pod，不经 GMS |
/// | `totalRamMb` | `ActivityManager.MemoryInfo.totalMem` | `ProcessInfo.physicalMemory` |
/// | `rxBytes` | `TrafficStats.getTotalRxBytes()` | `getifaddrs` 聚合（含回绕处理） |
/// | `freeBytes` | `StatFs.availableBytes` | `volumeAvailableCapacityForImportantUsage` |
/// | `online` | `ConnectivityManager` | `SCNetworkReachability` |
/// | `saveImageToGallery` | `MediaStore` | `PHPhotoLibrary` |
///
/// 另加三个**只有 iOS 用**的诊断方法（`readDiagLog` / `clearDiagLog` /
/// `diagPath`），因为这条线看不到控制台日志。
///
/// 再加一个 `memFootprintMb`（本进程 `phys_footprint`）：安卓没有对应物，
/// 它是 iOS 上判断「模型吃不吃得下」的唯一依据，见方法内注释。
///
/// **不实现 `FlutterPlugin` 协议**：`FlutterPlugin` 要求
/// `static func register(with registrar:)`，而这里需要的是「拿 messenger 自己
/// 建通道」——注册时机由 `KunjingAiPlugin` 统一控制（先 `DiagLog.bootstrap()`，
/// 再挂通道），四路桥共用一个入口。硬套协议反而要多写一个没人调的 register。
public class SystemBridge: NSObject {
  private static let channelName = "kunjingai/system"

  public static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    let instance = SystemBridge()
    channel.setMethodCallHandler { call, result in
      instance.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "hasGms":
      // iOS 没有 GMS 这个前置。这里的返回值在 Dart 侧只用来判「离线翻译引擎
      // 是否根本不可用」（`MlkitTranslatorEngine.isAvailable`），而 iOS 的
      // ML Kit 是编译期链接的独立 pod，不存在「设备没装 GMS」这种情况。
      // 真正的可用性由 `isModelDownloaded` 反映，不能在这里误报 false。
      DiagLog.Info("system.hasGms -> true (iOS 无 GMS 概念)")
      result(true)

    case "totalRamMb":
      let mb = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
      DiagLog.Info("system.totalRamMb -> \(mb)")
      result(mb)

    // 本进程当前占用（MB）。**这是 ASR 能否在 XR 上活下来的唯一实测依据。**
    //
    // `totalRamMb` 只能说明机器有 3 GB，但 iOS 不是「物理内存用满才杀」：
    // jetsam 盯的是本进程的 `phys_footprint`（≈ Xcode 内存报表 / Instruments
    // 里那个数），iPhone XR 这类 3 GB 机型给单个 App 的额度大致在 1.2~1.5 GB，
    // 超了直接 SIGKILL —— 没有 didReceiveMemoryWarning，也没有 Java 那样的
    // OOM 异常，Dart 侧看不到任何异常，表现就是「跑着跑着 App 没了」。
    //
    // 所以自检页在每次 ASR/TTS 前后各取一次这个值，差值才是模型真实吃的内存；
    // 拿 totalRamMb 去估算会严重低估（模型 600 MB + onnx 工作区 + KV 缓存）。
    case "memFootprintMb":
      let mb = Self.footprintMb()
      DiagLog.Info("system.memFootprintMb -> \(mb)")
      result(mb)

    case "rxBytes":
      let v = Self.receivedBytes()
      result(v)

    case "freeBytes":
      result(Self.freeBytes())

    case "online":
      let ok = Self.isOnline()
      DiagLog.Info("system.online -> \(ok)")
      result(ok)

    /// 当前有没有接耳机 / 外接音频输出（自动播报门控，没接只上屏不出声）。
    /// 读 `currentRoute.outputs`，同时看 `availableInputs`：录音会话（playAndRecord）
    /// 下输出可能还报内置扬声器，但插着的有线/蓝牙耳机仍会出现在输入口里。
    case "audioOut":
      result(Self.hasHeadphones())

    /// 系统层是否真的允许录音。
    ///
    /// 安卓侧除了运行时权限还要查 AppOps（运行时权限 granted 但 AppOps=ignore
    /// 时 AudioRecord 会被 AudioPolicy 拒绝）；iOS 没有 AppOps，这里读
    /// AVCaptureDevice 的授权状态，与 record 插件 hasPermission 同源。
    /// 注意：Dart 侧只在 record.hasPermission() 之后才调用，授权弹框由 record 负责。
    case "micAllowed":
      result(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)

    /// 屏幕常亮（问题 F）。
    ///
    /// `isIdleTimerDisabled` 是 iOS 唯一的「别自动锁屏」开关，**不需要权限**。
    /// 它作用于整个 App（不是某个页面），所以 Dart 侧用引用计数汇总后只下发
    /// 最终布尔值 —— 页面栈切换时 initState / dispose 的顺序没有保证，
    /// 逐页 toggle 会互相覆盖。
    ///
    /// 必须显式置回 false：这个 flag 不会随页面销毁自动失效，
    /// 忘了关 = 用户手机永不自动息屏，是很严重的耗电投诉。
    case "keepScreenOn":
      let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
      UIApplication.shared.isIdleTimerDisabled = on
      DiagLog.Info("system.keepScreenOn -> \(on)")
      result(true)

    case "saveImageToGallery":
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String, !path.isEmpty else {
        result("failed")
        return
      }
      Self.saveToGallery(path: path, result: result)

    case "readDiagLog":
      result(DiagLog.read())

    /// Dart 侧写日志。`sync: true` 走 [DiagLog.Fatal]（写完才返回），用于
    /// 「下一条日志可能永远写不出来」的场合 —— 典型是加载 ASR 前打点，
    /// 若被 jetsam 杀掉，重启读日志能看到最后一行是「开始加载」。
    case "appendDiagLog":
      let args = call.arguments as? [String: Any]
      let text = (args?["text"] as? String) ?? ""
      if text.isEmpty {
        result(nil)
        return
      }
      if args?["sync"] as? Bool == true {
        DiagLog.Fatal(text)
      } else {
        DiagLog.Info(text)
      }
      result(nil)

    case "clearDiagLog":
      DiagLog.clear()
      DiagLog.Info("diag: 已被清空")
      result(nil)

    case "diagPath":
      result(DiagLog.shared.path ?? "")

    // 机型 / 系统版本。Dart 侧没有 device_info_plus，且为了一个字段加依赖
    // 不值得（也多一个需要向审核解释的 SDK）。`machine` 是 Apple 的内部
    // 标识（iPhone11,8 = XR），自检页把它原样显示，便于对照性能档位。
    case "deviceInfo":
      var sys = utsname()
      uname(&sys)
      let machine = withUnsafePointer(to: &sys.machine) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
      }
      let v = ProcessInfo.processInfo.operatingSystemVersion
      result([
        "model": machine,
        "system": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
        "name": UIDevice.current.name,
      ])

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 耳机 / 外接音频输出

  private static func hasHeadphones() -> Bool {
    let session = AVAudioSession.sharedInstance()
    let headphonePorts: Set<AVAudioSession.Port> = [
      .headphones, .headsetMic, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
      .usbAudio,
    ]
    if session.currentRoute.outputs.contains(where: { headphonePorts.contains($0.portType) }) {
      return true
    }
    if let inputs = session.availableInputs,
       inputs.contains(where: { headphonePorts.contains($0.portType) }) {
      return true
    }
    return false
  }

  // MARK: - 内存

  /// 物理内存总量（MB）。
  ///
  /// 与安卓同量纲（kernel 预留后略小于标称）。XR 上报约 2.9 GB，
  /// 而 `index` 里的机型门槛按 4500/6000 写，判断逻辑不用改。
  private static func totalRamMb() -> Int {
    Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
  }

  /// 本进程的 `phys_footprint`（MB），失败返回 -1。
  ///
  /// 为什么不用 `task_basic_info.resident_size`：那是 RSS，把共享内存页也算进来，
  /// 且**不含 GPU / IOKit 映射**。jetsam 判的是 footprint —— 一个被 mmap 但从未
  /// 触碰的大模型文件，RSS 可能很小而 footprint 早已爆掉。调内存就得看同一个数。
  static func footprintMb() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
    )
    let kr = withUnsafeMutablePointer(to: &info) { p -> kern_return_t in
      p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { q in
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), q, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return -1 }
    return Int(info.phys_footprint / 1024 / 1024)
  }

  // MARK: - 内存现场看门狗

  private static var memTimer: DispatchSourceTimer?
  private static var memPressureSource: DispatchSourceMemoryPressure?
  private static var memMaxSeen = 0

  /// 打开「内存现场」记录。
  ///
  /// **为什么必须有**：iOS 上最致命的那类崩溃是 **SIGKILL** —— jetsam 或
  /// memorystatus 直接杀进程。它**不产生 crash 报告**、没有
  /// `didReceiveMemoryWarning`、Dart 侧也看不到任何异常，表现就是「用着用着
  /// App 突然没了」。事后翻 `diag.log` 只有崩溃前最后一条**业务**日志，
  /// 完全不知道那一刻吃了多少内存，只能靠猜。
  ///
  /// 两个触发源：
  /// 1. 系统内存压力事件（`warning` / `critical`）—— jetsam 动手前的最后警告；
  /// 2. 高水位轮询：`phys_footprint` 超过 [highWaterMb] 后每 3 秒采一次，
  ///    **只在创新高或每 15 秒** 落一行。阈值以下完全不写，正常使用零开销。
  ///
  /// 只用 `DiagLog.Fatal`（`queue.sync` + `synchronize()`）：普通 `Info` 是
  /// `queue.async`，进程被 SIGKILL 时队列里没写的全丢 —— 而那正好是唯一有用的几行。
  static func installMemWatch(highWaterMb: Int = 400) {
    guard memTimer == nil else { return }

    let pressure = DispatchSource.makeMemoryPressureSource(
      eventMask: [.warning, .critical], queue: .global(qos: .utility))
    pressure.setEventHandler {
      DiagLog.Fatal("mem: 系统内存压力 → footprint=\(footprintMb()) MB")
    }
    pressure.resume()
    memPressureSource = pressure

    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now() + 6, repeating: 3)
    timer.setEventHandler {
      let mb = footprintMb()
      guard mb >= highWaterMb else { return }
      let isNewHigh = mb > memMaxSeen
      if isNewHigh { memMaxSeen = mb }
      // 创新高必写（能看到爬升的拐点），否则每 15 秒写一行心跳。
      let tick = Int(Date().timeIntervalSince1970 / 3) % 5
      if isNewHigh || tick == 0 {
        DiagLog.Fatal("mem: footprint=\(mb) MB (峰值 \(memMaxSeen))")
      }
    }
    timer.resume()
    memTimer = timer
    DiagLog.Info("mem: 看门狗已启动（高水位 \(highWaterMb) MB）")
  }

  // MARK: - 存储

  /// data 分区可用字节数（对 App 可用的额度）。
  ///
  /// 必须用 `volumeAvailableCapacityForImportantUsage` 而不是
  /// `volumeAvailableCapacityKey`：后者是「还剩多少」，前者是「系统认为
  /// 值得为重要用途让出多少」，与安卓的 `StatFs.availableBytes` 语义更接近。
  /// 取不到返回 -1，Dart 侧据此跳过存储预检（不要因为量不到就拦下载）。
  private static func freeBytes() -> Int64 {
    let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey]
    if let url = URL(string: "file://" + NSHomeDirectory().addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!),  // swiftlint:disable:this force_unwrapping
       let v = try? url.resourceValues(forKeys: keys).volumeAvailableCapacityForImportantUsage {
      return Int64(v)
    }
    if let v = try? URL(fileURLWithPath: NSHomeDirectory())
      .resourceValues(forKeys: keys).volumeAvailableCapacityForImportantUsage {
      return Int64(v)
    }
    DiagLog.Warn("system.freeBytes 取不到，返回 -1")
    return -1
  }

  // MARK: - 网络

  /// 累计接收字节（自 App 启动起）。
  ///
  /// 安卓用 `TrafficStats.getTotalRxBytes()`。iOS 没有等价的系统 API，
  /// 只能用 `getifaddrs` 累加各网卡的 `ifi_ibytes` —— **这个字段是 32 位，
  /// 超过 4 GB 会回绕**。直接取会得到「越下越少」，Dart 侧据此反推的下载
  /// 进度就会倒退。所以这里维护每个网卡的上次值，按增量累加。
  private static var lastPerIf: [String: UInt32] = [:]
  private static var accumulated: UInt64 = 0
  private static let rxLock = NSLock()

  private static func receivedBytes() -> Int64 {
    var addrs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addrs) == 0, let first = addrs else {
      DiagLog.Warn("system.rxBytes getifaddrs 失败，返回 -1")
      return -1
    }
    defer { freeifaddrs(addrs) }

    rxLock.lock()
    defer { rxLock.unlock() }

    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = cursor {
      let ifa = cur.pointee
      let name = String(cString: ifa.ifa_name)
      // lo0 是环回，算进去会让进度凭空跳。
      if name != "lo0",
         let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
         let raw = ifa.ifa_data {
        let data = raw.assumingMemoryBound(to: if_data.self).pointee
        let now = data.ifi_ibytes
        let last = lastPerIf[name] ?? 0
        if now >= last {
          accumulated &+= UInt64(now - last)
        } else {
          // 32 位上溢：补上剩余部分再接着算。
          accumulated &+= UInt64(UInt32.max - last) + UInt64(now) + 1
        }
        lastPerIf[name] = now
      }
      cursor = ifa.ifa_next
    }
    return Int64(accumulated)
  }

  /// 当前是否有可用的网络连接（飞行模式 / 无 WiFi 无蜂窝时 false）。
  ///
  /// 对 `0.0.0.0` 建 reachability 是「有没有网卡在线」的标准判法，
  /// 不依赖具体域名可达 —— 域名可达性不能代表下载能力（这条在安卓侧
  /// 已经踩过，见 `mlkit_engine.dart` 的注释）。
  private static func isOnline() -> Bool {
    var zero = sockaddr_in()
    zero.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    zero.sin_family = sa_family_t(AF_INET)

    let reach: SCNetworkReachability? = withUnsafePointer(to: &zero) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        SCNetworkReachabilityCreateWithAddress(nil, sa)
      }
    }
    guard let r = reach else { return false }
    var flags = SCNetworkReachabilityFlags()
    guard SCNetworkReachabilityGetFlags(r, &flags) else { return false }
    let reachable = flags.contains(.reachable)
    let needsConnection = flags.contains(.connectionRequired)
    return reachable && !needsConnection
  }

  // MARK: - 相册

  /// 保存图片到系统相册。返回值必须是 `ok` / `denied` / 其它（Dart 侧约定）。
  ///
  /// `.addOnly` 只申请「添加」权限，不申请读取全部相册 —— 用户看到的授权
  /// 文案是「允许添加照片」，通过率比「访问所有照片」高得多。
  private static func saveToGallery(path: String, result: @escaping FlutterResult) {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: path) else {
      DiagLog.Error("saveImageToGallery: 文件不存在 \(path)")
      result("failed")
      return
    }

    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DiagLog.Warn("saveImageToGallery: 权限被拒 status=\(status.rawValue)")
        DispatchQueue.main.async { result("denied") }
        return
      }
      PHPhotoLibrary.shared().performChanges {
        PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
      } completionHandler: { ok, err in
        if ok {
          DiagLog.Info("saveImageToGallery: ok")
        } else {
          DiagLog.Error("saveImageToGallery: 失败 \(err?.localizedDescription ?? "-")")
        }
        DispatchQueue.main.async { result(ok ? "ok" : "failed") }
      }
    }
  }
}
