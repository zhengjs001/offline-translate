import Foundation

/// 落盘日志。
///
/// **为什么必须有**：iOS 这条线是「Windows 写代码 → GitHub Actions 编译 →
/// TestFlight 装机」，**没有 Xcode 调试器、看不到控制台**。`print` /
/// `NSLog` 在本机一行都读不到，崩溃现场只能靠 TestFlight 的符号化日志，
/// 那玩意儿还经常显示「无崩溃日志」。
///
/// 所以每个通道都把关键事件写进 `Documents/diag.log`，由隐藏自检页读出来、
/// 一键复制给开发。日志本身要能轮转，否则一次调试写满用户手机。
final class DiagLog {
  static let shared = DiagLog()

  /// 单文件上限 2 MB：超过就把旧内容砍掉一半，而不是删整个文件 ——
  /// 崩溃往往发生在「刚刚那几行」，保留尾部才有价值。
  private static let maxBytes = 2 * 1024 * 1024

  private let queue = DispatchQueue(label: "ai.kunjing.diag.log")
  private var url: URL?
  private let fmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss.SSS"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()

  private init() {}

  static func bootstrap() {
    shared.queue.sync {
      guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
        return
      }
      shared.url = dir.appendingPathComponent("diag.log")
    }
    Info("diag: 日志文件就绪 \(shared.path ?? "-")")
  }

  var path: String? {
    var p: String?
    queue.sync { p = url?.path }
    return p
  }

  static func Info(_ text: String) { log("I", text) }
  static func Warn(_ text: String) { log("W", text) }
  static func Error(_ text: String) { log("E", text) }

  private static func log(_ level: String, _ text: String) {
    shared.queue.async {
      guard let url = shared.url else { return }
      let line = "\(shared.fmt.string(from: Date())) [\(level)] \(text)\n"
      guard let data = line.data(using: .utf8) else { return }
      let fm = FileManager.default

      if !fm.fileExists(atPath: url.path) {
        fm.createFile(atPath: url.path, contents: data)
        return
      }
      if let attrs = try? fm.attributesOfItem(atPath: url.path),
         let size = attrs[.size] as? Int, size + data.count > maxBytes {
        // 砍掉前一半，留尾部现场。
        if let old = try? Data(contentsOf: url) {
          let keep = old.suffix(maxBytes / 2)
          try? (Data(keep) + data).write(to: url)
          return
        }
      }
      if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
      }
    }
  }

  /// 读出全文（自检页导出用）。
  static func read() -> String {
    var out = ""
    shared.queue.sync {
      guard let url = shared.url, let d = try? Data(contentsOf: url) else { return }
      out = String(data: d, encoding: .utf8) ?? ""
    }
    return out
  }

  static func clear() {
    shared.queue.sync {
      guard let url = shared.url else { return }
      try? FileManager.default.removeItem(at: url)
    }
  }
}
