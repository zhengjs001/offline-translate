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
  /// 每个文件上一次往 Dart 推事件的时间。`didWriteData` 一秒能来几十次，
  /// 每次都过通道会把主线程打成瓶颈，500 ms 足够界面动起来。
  private var lastEmit: [String: Date] = [:]
  /// 是否已把系统侧在途任务重新挂回内存表（见 [reattach]）。
  private var didReattach = false
  /// 系统给的 completionHandler：**必须等所有事件都交付完再调**，调早了系统会
  /// 认为我们处理完了并可能立刻挂起 App，剩下的事件就丢了。
  private var pendingCompletion: (() -> Void)?

  /// 「下完了」通知的**批次代次**。每次入队 +1，延后投递时比对代次，
  /// 代次变了就作废（见 [scheduleDoneNotice]）。
  private var doneNoticeGen = 0

  /// 延后多久再判定「这一批真的下完了」。取值要大于「文件之间的空档」：
  /// 真机实测 Dart 逐文件投递的间隔是 20 ms ~ 1.8 s（最大那个 568 MB 的
  /// decoder 权重会停将近 2 s），6 s 足够把这些空档全部吸收掉。
  private static let doneNoticeDelay: TimeInterval = 6

  /// App 是否还在前台。
  ///
  /// 前台一律不发「下完了」通知：界面里的进度条和完成态都在用户眼前，
  /// 再往通知中心投一条纯属噪音 —— 而且 `BgBridge` 的 `willPresent` 只挡横幅，
  /// **挡不住已经投递进去的那条**（2026-12-07 实测：一个包弹出 21 条）。
  private static var isForeground: Bool {
    UIApplication.shared.applicationState != .background
  }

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
    reattach()
  }

  /// 把「系统侧还在跑的任务」重新挂回内存表。
  ///
  /// 必须做：`taskIds` 只在内存里，App 被杀重启后这张表是空的。系统侧的下载
  /// 仍在继续（这正是后台会话的意义），但回调回来时按 `taskIdentifier` 找不到
  /// 对应的文件 —— 表现为「下完了却没人认领、Dart 永远等不到终态」。
  ///
  /// 靠 `taskDescription` 把 id 随任务一起存进系统，重启后按它对回来。
  private func reattach() {
    session.getAllTasks { [weak self] tasks in
      guard let self = self else { return }
      self.lock.lock()
      var matched = 0
      for t in tasks {
        guard let id = t.taskDescription, self.items[id] != nil else { continue }
        self.taskIds[t.taskIdentifier] = id
        self.items[id]?.state = "running"
        // 进度按 0 起算也无所谓：Dart 侧用自己的对账值取 max，不会倒退。
        matched += 1
      }
      if matched > self.active { self.active = matched }
      self.didReattach = true
      let a = self.active
      self.lock.unlock()
      if matched > 0 {
        DiagLog.Info("bgsession: 重启后挂回 \(matched) 个在途任务 active=\(a)")
      }
      self.persist()
    }
  }

  // MARK: - 对 Dart 的接口

  /// 交一批文件给系统去下。返回 `{queued, skipped, active}`。
  ///
  /// 幂等：**同一个 id 在途时不再建第二个任务**。Dart 侧「点继续」会把整包文件
  /// 重新交一遍，而其中可能有一个正在系统里跑（重启后挂回来的那种），重复建
  /// 任务会让同一个目标文件被两个任务先后写，白烧一遍流量。
  ///
  /// 已完成的（目标文件已存在）也跳过 —— Dart 会在下一轮自己校验 SHA，
  /// 这里只做最粗的「别重复下」。
  func enqueue(_ files: [[String: Any]]) -> [String: Any] {
    var queued = 0
    var skipped = 0
    var started: [String] = []

    lock.lock()
    // 这一批之前队列是不是空的：决定要不要发「正在后台下载」。
    let wasActive = active
    for f in files {
      guard let id = f["id"] as? String,
            let urlStr = f["url"] as? String,
            let dest = f["dest"] as? String,
            URL(string: urlStr) != nil else { continue }

      let st = items[id]?.state ?? ""
      if st == "running" || st == "queued" {
        skipped += 1
        continue
      }
      if FileManager.default.fileExists(atPath: dest) {
        skipped += 1
        continue
      }
      items[id] = Item(id: id, url: urlStr, dest: dest)
      if !order.contains(id) { order.append(id) }

      guard let url = URL(string: urlStr) else { continue }
      let task = session.downloadTask(with: url)
      // 关键：id 跟着任务进系统。App 被杀重启后靠它把回调对回文件（见 reattach）。
      task.taskDescription = id
      taskIds[task.taskIdentifier] = id
      active += 1
      items[id]?.state = "running"
      task.resume()
      started.append(id)
      // enqueue 是 Debug 级噪音，只在这里给 Dart 发一条「已排队」，
      // 让界面立刻从 0% 动起来，不必等第一个网络 chunk。
      emit(id, force: true)
      queued += 1
    }
    let a = active
    lock.unlock()

    persist()
    // 又来活了：把上一次排队的「下完了」作废。逐文件投递会让队列反复"空一下"，
    // 不做这一步就是一个包弹十条（见 scheduleDoneNotice）。
    cancelPendingDoneNotice()
    if queued > 0 {
      Self.ensureAuthOnce()
      // 「正在后台下载」只在**从零开始**且**不在前台**时发：逐文件投递会把它发十遍，
      // 而用户正盯着进度条的时候，这条通知纯属打扰。
      if wasActive == 0 && !Self.isForeground {
        BgBridge.postStart("正在后台下载资源（\(queued) 个文件）")
      }
    }
    DiagLog.Info("bgsession.enqueue queued=\(queued) skipped=\(skipped) active=\(a) "
      + "reattach=\(didReattach)")
    return ["queued": queued, "skipped": skipped, "active": a, "ids": started]
  }

  /// 取消下载。传 ids 只取消这些文件；不传（或空）取消全部。
  ///
  /// 为什么要支持按 id：用户可能只暂停其中一个包，而其它包还在后台下 ——
  /// 一刀切 cancelAll 会把别人的进度一起废掉。
  ///
  /// 不在这里改 `items` 状态：`cancel()` 会走 `didCompleteWithError`，
  /// 由回调统一置 failed + error=cancelled，避免两处写同一份状态。
  func cancel(ids: [String]) {
    let target = Set(ids)
    session.getAllTasks { tasks in
      for t in tasks {
        if target.isEmpty {
          t.cancel()
        } else if let d = t.taskDescription, target.contains(d) {
          t.cancel()
        }
      }
    }
    if !target.isEmpty {
      // 按 id 取消：状态交给回调改（cancel() 会回 didCompleteWithError，error=cancelled），
      // 这里不能顺手把 active/内存表清了 —— 其它文件还在跑。
      DiagLog.Info("bgsession.cancel \(target.count) 个文件")
      return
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
    // 推给 Dart 的节奏独立于落盘：界面 500 ms 动一次，文件 2 s 写一次。
    if let id = id { emit(id, force: false) }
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
      let size = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      item.done = size
      // 20 号问题 A：**搬运成功 ≠ 下完了**。
      //
      // 系统可能交付一个被截断的临时文件（CDN 提前关连接、任务被提前判定完成）。
      // 旧代码这里无条件 `state = "done"`，还顺手把 `total` 拉成与 `done` 同值 ——
      // 于是真机上出现「Dart 侧总共才 6%」而「原生说 15 个文件全 done」，
      // 经 `reconcileNative` 按清单尺寸换算后界面直接 100%，再点继续就是重下
      // （diag.log 15:36:30）。校验权本来就在 Dart（SHA + 尺寸），但它在后台被
      // 冻着跑不了，所以这道自检必须由原生补上。
      //
      // `total` 来自 didWriteData 的 totalBytesExpectedToWrite，某些分块/压缩
      // 响应会给 -1 或 0，只有 > 0 时才敢当依据。
      if item.total > 0 && size != item.total {
        item.state = "failed"
        item.error = "truncated"
        // 文件不在这里删：Dart 侧失败后会自己删（_awaitBatchFile 的 bad 分支），
        // 两边都删会让日志对不上。
        DiagLog.Error("bgsession: \(taskId) 搬运后尺寸不符 \(size)/\(item.total)，判 truncated")
      } else {
        if item.total < item.done { item.total = item.done }
        item.state = "done"
        item.error = ""
      }
    } catch {
      item.state = "failed"
      item.error = "move"
      DiagLog.Error("bgsession: 搬运失败 \(error.localizedDescription)")
    }
    lock.lock()
    items[taskId] = item
    emit(taskId, force: true)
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
      // 用户主动暂停 / 取消要单独标出来：那不是失败，别把它算进「有几个文件没下完」，
      // 也别为它弹完成通知。
      let ns = error as NSError
      it.error = ns.code == NSURLErrorCancelled ? "cancelled" : "net"
      items[id] = it
      emit(id, force: true)
    }
    lock.unlock()
    if let id = id {
      DiagLog.Warn("bgsession: \(id) 结束 \(error.localizedDescription)")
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
    // 用户暂停 / 取消不算「没下完」：那会在他自己按暂停后弹一条失败通知。
    let failCount = order.filter {
      guard let it = items[$0] else { return false }
      return it.state == "failed" && it.error != "cancelled"
    }.count
    lock.unlock()

    persist()
    DiagLog.Info("bgsession: 队列结束 done=\(doneCount) failed=\(failCount) active=\(a)")
    guard terminal && a <= 0 else { return }
    scheduleDoneNotice(doneCount: doneCount, failCount: failCount)
  }

  /// 排一条「下完了」通知，但**延后 [doneNoticeDelay] 秒**才真的投递。
  ///
  /// ## 为什么不能立刻发
  ///
  /// Dart 是**逐文件**投递的（`ModelDownloader._runMulti` 一次只 `bgEnqueue` 一个文件），
  /// 所以每下完一个文件，原生这边的队列就"看起来空了"——`terminal && a <= 0` 成立，
  /// 立刻发通知的结果是：一个 900 MB 的包（10 个文件）弹出 10 条「资源已下载完成」。
  /// 2026-12-07 真机实测一个包投递了 **21 条**完成通知 + 10 条「下载中」（后者是
  /// 每个文件入队都发一次造成的），通知中心直接被刷屏。
  ///
  /// ## 两把闸
  ///
  ///   * **延后 + 代次**：延后窗口里只要又来了一次 `enqueue`，代次就变了，这一次作废；
  ///   * **前台不发**：界面里本来就看得见，`willPresent` 只挡横幅、挡不住进通知中心。
  private func scheduleDoneNotice(doneCount: Int, failCount: Int) {
    guard !Self.isForeground else {
      DiagLog.Info("bgsession: 前台完成，不发通知 done=\(doneCount) failed=\(failCount)")
      return
    }
    let gen = cancelPendingDoneNotice()
    DispatchQueue.global().asyncAfter(deadline: .now() + Self.doneNoticeDelay) { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      let stillMine = gen == self.doneNoticeGen && self.active <= 0
      self.lock.unlock()
      guard stillMine else {
        DiagLog.Info("bgsession: 又有文件入队，取消这次完成通知")
        return
      }
      BgBridge.removeRunningNotification()
      if failCount == 0 && doneCount > 0 {
        BgBridge.postDone("资源已下载完成")
      } else if failCount > 0 {
        // 不报「失败」（后台下载失败对用户没有可操作性），只提示回来处理。
        BgBridge.postDone("有 \(failCount) 个文件没下完，打开应用继续")
      }
    }
  }

  /// 作废待发的完成通知，返回新的代次。
  @discardableResult
  private func cancelPendingDoneNotice() -> Int {
    lock.lock()
    doneNoticeGen &+= 1
    let gen = doneNoticeGen
    lock.unlock()
    return gen
  }

  /// 把某个文件的最新状态推给 Dart。**调用前必须已持有 `lock`**（NSLock 不可重入，
  /// 这里再取一次会死锁）。真正过通道的动作丢到主线程，避免在回调线程上碰 UI 通道。
  private func emit(_ id: String, force: Bool) {
    guard let it = items[id] else { return }
    if !force {
      let now = Date()
      if now.timeIntervalSince(lastEmit[id] ?? .distantPast) < 0.5 { return }
      lastEmit[id] = now
    }
    let payload: [String: Any] = [
      "id": it.id,
      "done": it.done,
      "total": it.total,
      "state": it.state,
      "error": it.error,
    ]
    DispatchQueue.main.async {
      BgBridge.emitFile(payload)
    }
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
