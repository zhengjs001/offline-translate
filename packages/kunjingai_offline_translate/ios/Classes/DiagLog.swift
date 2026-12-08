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

  /// **同步**落盘的一条日志，用于「下一行可能永远写不出来」的场合。
  ///
  /// 普通 [Info]/[Warn]/[Error] 走 `queue.async` —— 好处是不阻塞调用方，代价是
  /// 进程被 **SIGKILL** 时队列里还没写的全丢。而 iOS 上最要紧的那类崩溃恰恰
  /// 是 SIGKILL：ASR 模型把内存顶到 jetsam 阈值，系统直接杀，没有异常、
  /// 没有 `didReceiveMemoryWarning`、也没有 TestFlight 崩溃日志（它不是 crash）。
  ///
  /// 所以「开始加载 ASR」这类自杀式操作之前必须用这个：写完才返回，保证重启后
  /// 日志最后一行就是现场。用 `queue.sync` 而不是 `barrier` —— 后者只保证顺序，
  /// 不保证返回时已落盘。
  static func Fatal(_ text: String) {
    shared.queue.sync {
      // 兜底解析一次路径：崩溃处理器可能在 bootstrap 之前就被触发
      // （进程起不来时 register 根本没跑到），没有 url 就等于白写。
      if shared.url == nil {
        shared.url = FileManager.default
          .urls(for: .documentDirectory, in: .userDomainMask).first?
          .appendingPathComponent("diag.log")
      }
      guard let url = shared.url else { return }
      let line = "\(shared.fmt.string(from: Date())) [F] \(text)\n"
      guard let data = line.data(using: .utf8) else { return }
      // 这里刻意不做轮转：Fatal 一次会话最多几十行，为了它多读一遍 2 MB 文件
      // 反而拖慢「马上要死的进程」。
      if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: data)
        return
      }
      if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        // SIGKILL 前不一定有机会 close/flush，显式同步一次。
        try? handle.synchronize()
      }
    }
  }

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
