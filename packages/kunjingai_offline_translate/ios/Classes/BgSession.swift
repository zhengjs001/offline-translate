import Foundation
import UIKit

/// 后台下载会话（M2b）：把「按文件下载」交给系统守护进程。
///
/// ## 为什么非要这么做
///
/// `beginBackgroundTask` 只买到几十秒，450 MB 的 `tts.all` 下不完。而
/// `URLSessionConfiguration.background` 的任务由系统侧接管：App 挂起、甚至被
/// 上滑杀掉，下载都继续；下完再把 App 拉起来交付文件。
///
/// ## 代价（不是免费的，验收时别按 HttpClient 的行为套）
///
///   * 后台会话**只允许 upload / download task**，做不到「边收边写」，
///     所以「Range 续传到同一个 `.part`」在这里不成立 —— 每个文件是一次
///     `downloadTask`，系统写临时文件，下完才交给我们搬到目标路径；
///   * 中断只能靠 `resumeData` 续，而它在 App 被杀后**不保证还在**。
///     所以本层策略是：**单文件失败整文件重下**，由外层（Dart）决定还试不试。
///
/// 这三件事必须由原生做，Dart 做不了：系统只把事件交给 UIApplicationDelegate。
final class BgSession: NSObject, URLSessionDownloadDelegate {
  static let shared = BgSession()

  /// 会话标识。**永久固定**：系统按它把在途任务还给 App，改名等于把用户
  /// 正在下的几百 MB 全部丢掉（且任务会永远留在系统里没人认领）。
  static let sessionId = "ai.kunjing.offline-translate.download"

  private struct Item: Codable {
    let id: String
    let url: String
    let dest: String
    var done: Int64 = 0
    var total: Int64 = 0
    /// queued / running / done / failed
    var state: String = "queued"
    var error: String = ""
  }

  private var session: URLSession!
  private let lock = NSLock()
  private var items: [String: Item] = [:]
  private var order: [String] = []
  private var taskIds: [Int: String] = [:]
  private var active = 0
  private var lastFlush = Date.distantPast
  /// 系统给的 completionHandler：**必须等所有事件都交付完再调**，调早了系统会
  /// 认为我们处理完了并可能立刻挂起 App，剩下的事件就丢了。
  private var pendingCompletion: (() -> Void)?

  static var storeURL: URL {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    return dir.appendingPathComponent("bg_tasks.json")
  }

  private override init() {
    super.init()
    load()
    let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionId)
    // App 被杀后由系统重新拉起并交还事件 —— 不打开这个，后台任务等于一次性。
    cfg.sessionSendsLaunchEvents = true
    // 决策 4：跟前台一致，蜂窝也下（不在后台偷偷改规则）。
    cfg.allowsCellularAccess = true
    // 用户**主动点了下载**，必须立刻开始，不能等系统觉得"合适的时机"
    // （discretionary 默认 true，可能拖到充电 + Wi-Fi 才动）。
    cfg.isDiscretionary = false
    // 弱网先等，别一上来就失败 —— 地铁里出站那几秒不该把任务打成 failed。
    cfg.waitsForConnectivity = true
    session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    DiagLog.Info("bgsession: 会话就绪，队列 \(order.count) 项，active=\(active)")
  }

  // MARK: - 对 Dart 的接口

  /// 交一批文件给系统去下。返回 `{queued, skipped, active}`。
  ///
  /// 已完成的（状态 done 或目标文件已存在）直接跳过 —— Dart 会在下一轮自己校验
  /// SHA，这里只做最粗的「别重复下」。
  func enqueue(_ files: [[String: Any]]) -> [String: Any] {
    var queued = 0
    var skipped = 0

    lock.lock()
    for f in files {
      guard let id = f["id"] as? String,
            let urlStr = f["url"] as? String,
            let dest = f["dest"] as? String,
            URL(string: urlStr) != nil else { continue }

      if items[id]?.state == "done" || FileManager.default.fileExists(atPath: dest) {
        skipped += 1
        continue
      }
      items[id] = Item(id: id, url: urlStr, dest: dest)
      if !order.contains(id) { order.append(id) }

      guard let url = URL(string: urlStr) else { continue }
      let task = session.downloadTask(with: url)
      taskIds[task.taskIdentifier] = id
      active += 1
      items[id]?.state = "running"
      task.resume()
      queued += 1
    }
    let a = active
    lock.unlock()

    persist()
    if queued > 0 {
      Self.ensureAuthOnce()
      BgBridge.postStart("正在后台下载资源（\(queued) 个文件）")
    }
    DiagLog.Info("bgsession.enqueue queued=\(queued) skipped=\(skipped) active=\(a)")
    return ["queued": queued, "skipped": skipped, "active": a]
  }

  /// 全部取消（用户点取消 / 清缓存）。已完成的不动。
  func cancelAll() {
    session.getAllTasks { tasks in
      for t in tasks { t.cancel() }
    }
    lock.lock()
    for id in order {
      if items[id]?.state == "running" || items[id]?.state == "queued" {
        items[id]?.state = "failed"
        items[id]?.error = "cancelled"
      }
    }
    taskIds.removeAll()
    active = 0
    lock.unlock()
    persist()
    BgBridge.removeRunningNotification()
    DiagLog.Info("bgsession.cancelAll")
  }

  /// 给 Dart 对账用的快照：每个文件的真实进度与状态。
  ///
  /// **这是「后台下了多少」的唯一真源**：Dart 在后台被冻住，它自己的计数一定落后；
  /// 回前台只能读这个。
  func snapshot() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    var list: [[String: Any]] = []
    for id in order {
      guard let it = items[id] else { continue }
      list.append([
        "id": it.id,
        "dest": it.dest,
        "done": it.done,
        "total": it.total,
        "state": it.state,
        "error": it.error,
      ])
    }
    return ["nativeActive": active, "nativeTasks": list]
  }

  // MARK: - AppDelegate 交还事件

  /// 系统在后台把 App 拉起来交付事件时调用（由 `BgAppDelegateHook` 转发）。
  ///
  /// 只存 completion，真正调用的位置在 `urlSessionDidFinishEvents` —— 那时
  /// 所有事件都已交付完，早调会被系统认为「空闲了」而挂起进程。
  func handleEvents(identifier: String, completion: @escaping () -> Void) {
    guard identifier == Self.sessionId else {
      // 不是我们的会话（客户自己也有后台上传/下载）：原样还回去。
      completion()
      return
    }
    lock.lock()
    pendingCompletion = completion
    lock.unlock()
    DiagLog.Info("bgsession: 系统交还事件，队列 \(order.count) 项")
  }

  // MARK: - URLSessionDownloadDelegate

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    lock.lock()
    let id = taskIds[downloadTask.taskIdentifier]
    if let id = id, var it = items[id] {
      it.done = totalBytesWritten
      if totalBytesExpectedToWrite > 0 { it.total = totalBytesExpectedToWrite }
      it.state = "running"
      items[id] = it
    }
    // 每 2 秒落一次盘：每个 chunk 都写文件，会把主线程之外的 IO 打成瓶颈，
    // 而这个文件只是给「App 被杀后对账」用的，2 秒精度足够。
    let due = Date().timeIntervalSince(lastFlush) >= 2
    if due { lastFlush = Date() }
    lock.unlock()
    if due { persist() }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    lock.lock()
    let id = taskIds.removeValue(forKey: downloadTask.taskIdentifier)
    let found = id.flatMap { items[$0] }
    lock.unlock()
    guard let taskId = id, var item = found else { return }

    // 系统给的临时文件在回调返回后就会被删，必须**同步**搬走。
    let dest = URL(fileURLWithPath: item.dest)
    do {
      try FileManager.default.createDirectory(
        at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      if FileManager.default.fileExists(atPath: dest.path) {
        try FileManager.default.removeItem(at: dest)
      }
      try FileManager.default.moveItem(at: location, to: dest)
      let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
      item.done = Int64(size)
      if item.total < item.done { item.total = item.done }
      item.state = "done"
      item.error = ""
    } catch {
      item.state = "failed"
      item.error = "move"
      DiagLog.Error("bgsession: 搬运失败 \(error.localizedDescription)")
    }
    lock.lock()
    items[taskId] = item
    lock.unlock()
    completeOne(taskId: taskId)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    guard let error = error else { return }  // 成功走 didFinishDownloadingTo
    lock.lock()
    let id = taskIds.removeValue(forKey: task.taskIdentifier)
    if let id = id, var it = items[id] {
      it.state = "failed"
      // 上滑强杀 / 系统回收时的错误码没有参考价值，归一成 net，外层只看「没下完」。
      it.error = "net"
      items[id] = it
    }
    lock.unlock()
    if let id = id {
      DiagLog.Warn("bgsession: \(id) 失败 \(error.localizedDescription)")
      completeOne(taskId: id)
    }
  }

  /// 系统说「这个后台会话的事件都交付完了」—— 这时才调 completionHandler。
  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    lock.lock()
    let c = pendingCompletion
    pendingCompletion = nil
    lock.unlock()
    guard let c = c else { return }
    DispatchQueue.main.async { c() }
    DiagLog.Info("bgsession: 事件交付完毕，已回调 completionHandler")
  }

  // MARK: - 内部

  private func completeOne(taskId: String) {
    lock.lock()
    if active > 0 { active -= 1 }
    let a = active
    let terminal = order.allSatisfy { s in
      guard let it = items[s] else { return true }
      return it.state == "done" || it.state == "failed"
    }
    let doneCount = order.filter { items[$0]?.state == "done" }.count
    let failCount = order.filter { items[$0]?.state == "failed" }.count
    lock.unlock()

    persist()
    guard terminal && a <= 0 else { return }

    BgBridge.removeRunningNotification()
    if failCount == 0 && doneCount > 0 {
      BgBridge.postDone("资源已下载完成")
    } else if failCount > 0 {
      // 不报「失败」（后台下载失败对用户没有可操作性），只提示回来处理。
      BgBridge.postDone("有 \(failCount) 个文件没下完，打开应用继续")
    }
    DiagLog.Info("bgsession: 队列结束 done=\(doneCount) failed=\(failCount)")
  }

  private static func ensureAuthOnce() {
    BgBridge.ensureAuthOnce()
  }

  private func load() {
    guard let data = try? Data(contentsOf: Self.storeURL),
          let list = try? JSONDecoder().decode([Item].self, from: data) else { return }
    lock.lock()
    for it in list {
      items[it.id] = it
      order.append(it.id)
      // App 被杀过：内存里的任务表已空，但系统侧可能还在下。先都标成 queued，
      // 由 `enqueue` 重建 task（已完成的会被 dest 存在性跳过）。
      if it.state == "running" { items[it.id]?.state = "queued" }
    }
    lock.unlock()
  }

  private func persist() {
    lock.lock()
    let list = order.compactMap { items[$0] }
    lock.unlock()
    guard let data = try? JSONEncoder().encode(list) else { return }
    try? data.write(to: Self.storeURL, options: .atomic)
  }
}
