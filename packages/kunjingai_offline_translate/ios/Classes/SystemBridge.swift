import Flutter
import Foundation
import Photos
import SystemConfiguration
import UIKit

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

    case "rxBytes":
      let v = Self.receivedBytes()
      result(v)

    case "freeBytes":
      result(Self.freeBytes())

    case "online":
      let ok = Self.isOnline()
      DiagLog.Info("system.online -> \(ok)")
      result(ok)

    case "saveImageToGallery":
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String, !path.isEmpty else {
        result("failed")
        return
      }
      Self.saveToGallery(path: path, result: result)

    case "readDiagLog":
      result(DiagLog.read())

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

  // MARK: - 内存

  /// 物理内存总量（MB）。
  ///
  /// 与安卓同量纲（kernel 预留后略小于标称）。XR 上报约 2.9 GB，
  /// 而 `index` 里的机型门槛按 4500/6000 写，判断逻辑不用改。
  private static func totalRamMb() -> Int {
    Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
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
