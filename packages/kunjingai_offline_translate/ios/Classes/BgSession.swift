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
///   * **后台会话本来就会一直等网络**（`waitsForConnectivity` 对它无效，见
///     [init] 的注释），所以「断网期间谁在等」这一半不用我们操心；
///     真正缺的是「断了之后谁重投」—— 见下面的自重投策略。
///
/// ## 自重投策略（23 号问题 D，2026-12-12）
///
/// 旧策略是「单文件失败整文件重下，由 Dart 决定还试不试」。在 24 小时弱网场景下
/// 这条策略是致命的，两个原因叠在一起：
///
///   1. 重投的调用者**只有 Dart**（`enqueue` 只从 `model_downloader.dart` 来）。
///      而 App 在后台/锁屏时 Dart 被冻住，于是「断一次 = 停到用户下次打开 App」。
///   2. 整文件重下。最大单文件 568 MB，24 小时平均带宽约 19 KB/s —— 重下一次
///      要 8.3 小时，等于把三分之一的时间预算白扔。
///
/// 现在的做法：**网络类错误在委托回调返回前立即重建任务**（有 `resumeData` 就带，
/// 没有就整文件），一次中断只损失几百 KB。
///
/// 为什么必须是「回调返回前立即重建」而不是「延时几秒再重投」：iOS 交付完事件后
/// 几秒内就会挂起进程，**挂起期间 `Timer` / `asyncAfter` / `DispatchSourceTimer`
/// 一律不推进**。排一个 1 秒后的定时器，在锁屏场景下等于什么都没写。委托回调
/// 本身是系统专门为「你还有事要做」留的窗口，这是唯一可靠的时机。
///
/// 为什么不需要 `NWPathMonitor`：重建出来的任务处于「等网」态，网络回来由系统
/// 自动恢复（后台会话的默认行为）。再挂一个监控既多余，又会被挂起 —— 把可靠性
/// 押在它身上反而更脆。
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

    // ---- 以下 4 个字段是 2026-12-12 新增（23 号问题 D），老落盘文件里没有 ----
    // 所以 `init(from:)` 是手写的：合成解码器遇到「非可选键缺失」会直接抛错，
    // 而不是回退到属性默认值；而 `load()` 是 `try?` —— 一次抛错就是整份队列被
    // 丢弃，界面上从「下了 800 MB」变成「没下过」。

    /// 连续「无字节推进」的网络失败次数。只要有字节进来就归零（见 [didWriteData]）。
    var netTries: Int = 0
    /// 这个文件一共重投过多少次（完成任务时清零，只作跑飞的粗闸）。
    var tries: Int = 0
    /// 已经用掉过一份**落盘**的 `resumeData`。系统消费掉即失效，不能反复拿同一份
    /// 去试 —— 再来一次失败且拿不到新令牌时，必须回退整文件重下。
    var resumed: Bool = false
    /// 本次任务是「从第几个字节续上来的」。
    ///
    /// 续传任务的 `totalBytesWritten` 从 0 起算，直接当总进度写会让界面倒退
    /// （Dart 侧虽然取 max 兜住了，但快照是它唯一真源，没必要让真源骗人）。
    var resumedFrom: Int64 = 0

    init(id: String, url: String, dest: String) {
      self.id = id
      self.url = url
      self.dest = dest
    }

    /// 时间只在 `enqueue` 建新条目时用 `Item(id:url:dest:)`；解码走这里。
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = try c.decode(String.self, forKey: .id)
      url = try c.decode(String.self, forKey: .url)
      dest = try c.decode(String.self, forKey: .dest)
      // ---- 以下这几项老版本没有，缺了就当默认值 ----
      done = (try? c.decode(Int64.self, forKey: .done)) ?? 0
      total = (try? c.decode(Int64.self, forKey: .total)) ?? 0
      state = (try? c.decode(String.self, forKey: .state)) ?? "queued"
      error = (try? c.decode(String.self, forKey: .error)) ?? ""
      netTries = (try? c.decode(Int.self, forKey: .netTries)) ?? 0
      tries = (try? c.decode(Int.self, forKey: .tries)) ?? 0
      resumed = (try? c.decode(Bool.self, forKey: .resumed)) ?? false
      resumedFrom = (try? c.decode(Int64.self, forKey: .resumedFrom)) ?? 0
    }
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

  /// 连续「无字节推进」的网络失败重投上限。
  ///
  /// 为什么必须封顶：如果失败的原因是「系统认为有网、但服务器连不上」，重建出来的
  /// 任务会立刻再失败 —— 立即重建就退化成热循环，烧电发热、还可能被系统掐掉。
  /// 这是**连续**计数（有字节进来就归零），所以真·弱网下（每轮都能捞回几百 KB）
  /// 永远碰不到这个闸。
  private static let maxConsecutiveNetRetries = 12

  /// 单文件总重投上限。只是防跑飞的粗闸：24 小时里断几十次是正常的，判准靠上面
  /// 那个「连续」闸。到顶就停手置 `failed` 等用户，不空转（23 号 3.3 必守第 4 条）。
  private static let maxTotalTries = 200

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

  /// `resumeData` 的落盘目录 —— 按 23 号 3.3 第 10 条「落在 `bg_tasks.json` 旁边」。
  ///
  /// 单独存文件而不是塞进 JSON：`persist()` 每 2 秒重写一遍整份清单，把几 KB 的
  /// 二进制 base64 塞进去等于白写几十遍。而 `resumeData` 只在失败时产生一次。
  static var resumeDir: URL {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    return dir.appendingPathComponent("bg_resume", isDirectory: true)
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
    // 弱网先等，别一上来就失败。
    //
    // **但别把后台的可靠性押在这个属性上**：Apple 文档写得很直白 ——
    // `urlSession(_:taskIsWaitingForConnectivity:)` 的说明是「**绝不会为后台会话
    // 调用此方法，因为对于这些会话，`waitsForConnectivity` 会被忽略**」，而
    // 《Pausing and Resuming Downloads》里也说「使用后台配置的下载会自动处理恢复」。
    // 也就是说：后台会话**本来就会一直等网络**，不需要我们开这个开关。
    //
    // 保留它只有两个无害的作用：① 万一将来这个会话被改成非后台（有人要 `didWriteData`
    // 里的精确回调节奏），语义不会突然变；② 让读代码的人看得出「等网」是有意的。
    // **真正补洞的是 `didCompleteWithError` 里的立即重建**，不是这一行。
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
      // 挂不回来的那些，自己重投（见 reviveOrphans）。
      self.reviveOrphans()
    }
  }

  /// 系统侧已经没有任务、清单里却还写着「在跑」的文件 —— 我们替 Dart 把它们投出去。
  ///
  /// ## 为什么必须补这一步
  ///
  /// [reattach] 只能接回**系统还记得的**任务。上滑强杀 / 设备重启 / 系统回收之后
  /// 系统侧一个任务都不剩，而 App 被拉起交付事件的这一刻只有原生在场（Dart 还没
  /// 起来）。旧实现到这里就断了：清单里写着 running，没有任何一方重投 —— 这正是
  /// 23 号问题 D ③ 那张表里「❌ 无人接」的白纸黑字。
  ///
  /// ## 边界（越界会自己造 bug，别扩）
  ///
  ///   * 只捞 `queued`：[load] 把落盘的 `running` 归一成 `queued`，正是「上次还活着
  ///     时正在下」的那批。`failed` 一律不碰 —— 用户按的暂停（`cancelled`）和跑满
  ///     预算的失败都在那一档，自动复活就是违背 Q-3'「手动暂停绝不自动续」。
  ///   * 目标文件已存在 → 直接记 `done`，不重投（该文件上回其实下完了）。
  ///   * 预算用尽 → 置 `failed` 停手，不空转。
  private func reviveOrphans() {
    lock.lock()
    var started = 0
    for id in order {
      guard let it = items[id], it.state == "queued" else { continue }
      // `reattach` 已经把它接回去了（同一个文件在系统里还活着）。
      if taskIds.values.contains(id) { continue }
      if FileManager.default.fileExists(atPath: it.dest) {
        items[id]?.state = "done"
        continue
      }
      if it.tries >= Self.maxTotalTries {
        items[id]?.state = "failed"
        items[id]?.error = "net"
        DiagLog.Warn("bgsession: \(id) 重投预算用尽，停手等用户")
        continue
      }
      if startTask(id: id, urlStr: it.url, resumeData: loadResume(id)) != nil {
        started += 1
        // `emit` 的约定是「调用前必须已持有 lock」，所以在这里发，别挪到解锁之后。
        emit(id, force: true)
      }
    }
    let a = active
    lock.unlock()
    guard started > 0 else { return }
    persist()
    DiagLog.Info("bgsession: 系统侧无任务，自行重投 \(started) 个（active=\(a)）")
  }

  /// 建一个任务并 `resume()`。**调用前必须已持有 `lock`**（它改 `items` / `taskIds`
  /// / `active`，违反约定会与回调互相踩）。
  ///
  /// 三件事不能漏：
  ///   ① **先摘旧映射再建新的**：`taskIdentifier` 是系统复用的小整数，先建后摘会
  ///      把刚登记的新映射删掉 —— 回调回来认不出文件，表现是「下完了没人认领」；
  ///   ② `taskDescription` 每次都要重写：`reattach` 完全靠它对回 id，
  ///      续传重建时漏写等于白干（20 号问题 A 踩过一次）；
  ///   ③ 计入 `active`：`completeOne` 靠它判「整批结束」。
  @discardableResult
  private func startTask(
    id: String,
    urlStr: String,
    resumeData: Data?
  ) -> URLSessionDownloadTask? {
    taskIds = taskIds.filter { $0.value != id }

    var task: URLSessionDownloadTask?
    var usedResume = false
    // 是否有令牌可用由**调用方**判定（各自掌握不同信息：`didCompleteWithError`
    // 手里是刚从 error 里捞的新令牌，`enqueue` / `reviveOrphans` 用的是盘里那份）。
    // 这里不再拿 `resumed` 二次判 —— 会与「新令牌」打架，把续传降级成整文件重下。
    if var it = items[id], let rd = Self.usableResumeData(resumeData) {
      // 无效 / 失配的 resumeData 会让这个调用抛 ObjC 异常，Swift 拦不住 ——
      // 真崩了只能靠这行面包屑在 diag 里留下「崩在续传上」。
      CrashGuard.breadcrumb("bgsession resume \(id) \(rd.count)B")
      task = session.downloadTask(withResumeData: rd)
      usedResume = true
      // 续上来的起点先按「已落盘字节」估，`didResumeAtOffset` 会给出真值再纠正。
      it.resumedFrom = it.done
      it.resumed = true
      items[id] = it
    } else if var it = items[id] {
      it.resumedFrom = 0
      items[id] = it
      // 整文件重下：盘里那份续传令牌已经作废（要么用过了、要么本来就没有），
      // 留着只会在下次启动被当成本钱试一遍，白花一次往返。
      clearResume(id)
    }
    if task == nil {
      guard let url = URL(string: urlStr) else { return nil }
      task = session.downloadTask(with: url)
    }
    guard let t = task else { return nil }

    t.taskDescription = id
    taskIds[t.taskIdentifier] = id
    if var it = items[id] {
      it.state = "running"
      it.error = ""
      it.tries += 1
      items[id] = it
    }
    active += 1
    t.resume()
    if usedResume {
      DiagLog.Info("bgsession: \(id) 用 resumeData 续传（第 \(items[id]?.tries ?? 0) 次）")
    }
    return t
  }

  // MARK: - resumeData 落盘（尽力而为，不承诺）

  /// `resumeData` 用之前的体检。
  ///
  /// 两个坑，顺序不能反：
  ///   ① **垃圾数据会抛 ObjC 异常**（`NSInvalidArgumentException`，Swift 接不住、
  ///      进程直接没），所以先按 plist 解析一遍，解不出字典就丢掉，绝不硬递；
  ///   ② 它指向系统临时目录里的分片，系统可能已经清理。这一条**没法廉价检测**
  ///      （后台会话的分片在守护进程容器里，路径对 App 不一定可见），只能靠
  ///      「用了之后立刻又失败就回退整文件」兜底（见 `Item.resumed`）。
  private static func usableResumeData(_ data: Data?) -> Data? {
    guard let data = data, data.count > 64 else { return nil }
    // 分两句写，别写成 `try? ... as? [String: Any]`：`try?` 与 `as?` 的优先级会让
    // 结果变成双层可选，`guard let` 只剥一层，后面的 `.isEmpty` 就编译不过。
    let parsed: Any
    do {
      parsed = try PropertyListSerialization.propertyList(
        from: data, options: [], format: nil)
    } catch {
      return nil
    }
    guard let dict = parsed as? [String: Any], !dict.isEmpty else { return nil }
    return data
  }

  /// 文件 id（`<包 id>|<包内路径>`）带 `|` 和 `/`，不能直接当文件名。
  private static func resumeFile(_ id: String) -> URL {
    let safe = id
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "|", with: "_")
    return resumeDir.appendingPathComponent("\(safe).bin")
  }

  private func saveResume(_ id: String, _ data: Data) {
    guard Self.usableResumeData(data) != nil else { return }
    do {
      try FileManager.default.createDirectory(
        at: Self.resumeDir, withIntermediateDirectories: true)
      try data.write(to: Self.resumeFile(id), options: .atomic)
    } catch {
      DiagLog.Warn("bgsession: resumeData 落盘失败 \(id) \(error.localizedDescription)")
    }
  }

  private func loadResume(_ id: String) -> Data? {
    guard let d = try? Data(contentsOf: Self.resumeFile(id)) else { return nil }
    return Self.usableResumeData(d)
  }

  private func clearResume(_ id: String) {
    try? FileManager.default.removeItem(at: Self.resumeFile(id))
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

      // 交给 [startTask] 统一建任务：`taskDescription` 登记、旧映射摘除、active 计数
      // 都在那一处做，避免三个调用点各写一份、漏一处就出「下完了没人认领」。
      // 有落盘的 resumeData 就带上续传（App 被杀前留下的那份），带不上就整文件下。
      guard startTask(id: id, urlStr: urlStr, resumeData: loadResume(id)) != nil else {
        items[id]?.state = "failed"
        items[id]?.error = "url"
        continue
      }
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
  /// ## 为什么现在**也**当场写状态（2026-12-12 改）
  ///
  /// 旧注释写着「状态交给回调改」。真机场景里有个缝：`cancel()` 是异步的（要走
  /// `getAllTasks`），如果进程在这几毫秒里被回收，落盘的清单还写着 `running`，
  /// 下次启动 [load] 会把它归一成 `queued`，[reviveOrphans] 立刻自动复活一个用户
  /// 刚按了暂停的包 —— 那就是明目张胆地违背 Q-3'。
  ///
  /// 所以先当场标成 `failed / cancelled` 并落盘，回调再改一遍是幂等的（同一个值）。
  /// `cancelled` 是终态：既不进原生重投，也不会被 `reviveOrphans` 捞。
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
      lock.lock()
      for id in target {
        if items[id]?.state == "running" || items[id]?.state == "queued"
          || items[id]?.state == "failed" {
          items[id]?.state = "failed"
          items[id]?.error = "cancelled"
        }
      }
      lock.unlock()
      // 用户不要这个文件了，续传令牌一起扔掉，别在磁盘上攒垃圾。
      for id in target { clearResume(id) }
      persist()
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
    for id in order { clearResume(id) }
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
      // 续传任务的 `totalBytesWritten` **从 0 起算**，直接当总进度写会让界面倒退回
      // 断点处 —— 得把断点偏移加回去（`didResumeAtOffset` 给的才是真值）。
      let base = it.resumedFrom
      var done = base + totalBytesWritten
      if it.total > 0 && done > it.total { done = it.total }
      it.done = done
      if totalBytesExpectedToWrite > 0 { it.total = base + totalBytesExpectedToWrite }
      it.state = "running"
      // 真的有字节进来了：撤销「连续失败」计数。重投预算就是靠这一行滚动的 ——
      // 弱网下每轮都能捞回几百 KB 的文件，永远碰不到上限；只有「一次都连不上」
      // 才会把 12 次耗光，那时停手才是对的。
      if bytesWritten > 0 { it.netTries = 0 }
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

  /// 续传真的接上了：系统告诉我们「从第几个字节开始」。
  ///
  /// 这个回调是**唯一可信的断点位置**。`startTask` 里那个「按已落盘字节估」的
  /// `resumedFrom` 只是给第一个 `didWriteData` 之前的空档兜底（那时界面别倒退），
  /// 拿到真值就立刻纠正 —— 估高了会让进度虚高、估低了会让进度条原地退一格。
  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didResumeAtOffset fileOffset: Int64,
    expectedTotalBytes: Int64
  ) {
    lock.lock()
    if let id = taskIds[downloadTask.taskIdentifier], var it = items[id] {
      it.resumedFrom = fileOffset
      if expectedTotalBytes > 0 { it.total = expectedTotalBytes }
      // 进度回落到真实断点（不是 0，也不是虚高的估算值）。
      it.done = fileOffset
      items[id] = it
      emit(id, force: true)
      let total = it.total
      lock.unlock()
      DiagLog.Info("bgsession: \(id) 续传接上，从 \(fileOffset)B / \(total)B 继续")
      return
    }
    lock.unlock()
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
        // 这个文件彻底齐了：续传令牌和重投计数都归零，别在磁盘上攒垃圾。
        item.netTries = 0
        item.tries = 0
        item.resumed = false
        item.resumedFrom = 0
        clearResume(taskId)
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
    completeOne()
  }

  /// 任务结束（带错误）。**整个自重投策略就落在这个方法里。**
  ///
  /// 三条路，判据从句粗到细：
  ///   1. `cancelled` → 用户按的暂停 / 取消：置终态、清续传令牌、**绝不重投**（Q-3'）；
  ///   2. 网络类错误且预算还有 → **就地重建任务**（带 `resumeData` 更好），不调
  ///      `completeOne`（一换一，`active` 不变）；
  ///   3. 其余（HTTP 错、磁盘满、搬运失败、预算用尽）→ 置 `failed` 交给 Dart / 用户。
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    guard let error = error else { return }  // 成功走 didFinishDownloadingTo

    let ns = error as NSError

    lock.lock()
    guard let id = taskIds.removeValue(forKey: task.taskIdentifier) else {
      // 不认识的 taskIdentifier：`reattach` 还没来得及挂回来，或者已经被 cancelAll
      // 清表。没有 id 就无从重投，交给 `completeOne` 收尾以免 `active` 只增不减。
      lock.unlock()
      completeOne()
      return
    }

    // ---- 路 1：用户按的暂停 / 取消 ----
    if ns.code == NSURLErrorCancelled {
      if var it = items[id] {
        it.state = "failed"
        it.error = "cancelled"
        items[id] = it
        emit(id, force: true)
      }
      lock.unlock()
      DiagLog.Info("bgsession: \(id) 已取消，不重投")
      clearResume(id)
      completeOne()
      return
    }

    guard var it = items[id] else {
      lock.unlock()
      completeOne()
      return
    }

    let networkish = Self.isNetworkError(ns)
    let budgetLeft = it.netTries < Self.maxConsecutiveNetRetries
      && it.tries < Self.maxTotalTries

    // ---- 路 2：网络类错误 + 预算还有 → 就地重建 ----
    if networkish && budgetLeft {
      it.netTries += 1

      // 续传令牌的唯一正规来源就是 error.userInfo（Apple《Pausing and Resuming
      // Downloads》明写）。拿不到才退回上回落盘的那份 —— 那份只在「进程重启后
      // 第一次」用，用掉就作废（`resumed`）。
      var rd = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
      if let fresh = rd {
        // 落一份盘：万一这次重建后进程又被杀，下次冷启动还能接着试。
        saveResume(id, fresh)
      } else if !it.resumed {
        rd = loadResume(id)
      }
      // 「这份令牌已用掉」由 `startTask` 里的 `it.resumed = true` 记账，
      // 这里不能先置 —— 置了会让 startTask 认不出这是可用的新令牌。

      it.state = "running"
      it.error = ""
      items[id] = it

      // **就在这一行重建**，不排定时器。理由见类注释：回调返回后 App 随时被挂起，
      // 挂起期间任何延迟执行都不会跑 —— 那正是旧实现「断了就停住」的根因。
      let rebuilt = startTask(id: id, urlStr: it.url, resumeData: rd)
      let tries = items[id]?.tries ?? 0
      let net = it.netTries
      if rebuilt != nil {
        emit(id, force: true)
        lock.unlock()
        persist()
        DiagLog.Warn("bgsession: \(id) 网络中断（\(ns.code)）已就地重建"
          + "（第 \(tries) 次，连续失败 \(net)/\(Self.maxConsecutiveNetRetries)，"
          + "续传=\(rd != nil)）")
        return  // 一换一：不调 completeOne，active 不减
      }
      // 重建失败（url 解析不出来）→ 落到下面置 failed。
    }

    // ---- 路 3：不重投 ----
    //
    // 非网络类错误不能立即重投：403 / 磁盘满 / 清单不符重投多少次都是同一个结果，
    // 而「立即重投」在这里会变成热循环（烧电、发热，还可能被系统掐掉）。
    // 网络类但预算用尽同理 —— 到顶就停手等用户（23 号 3.3 必守第 4 条）。
    if it.error.isEmpty {
      it.error = networkish ? "net" : "other"
    }
    it.state = "failed"
    items[id] = it
    emit(id, force: true)
    let code = ns.code
    let errText = it.error
    lock.unlock()
    persist()
    DiagLog.Warn("bgsession: \(id) 结束 err=\(errText) code=\(code)"
      + "（连续 \(it.netTries) / 共 \(it.tries) 次，网络类=\(networkish)）")
    completeOne()
  }

  /// 这一组错误码的共同点：**换个时间再试有可能成**。
  ///
  /// 故意不在这里的：`NSURLErrorCancelled`（用户按的暂停，重投就是违背 Q-3'）、
  /// HTTP 状态类失败（403 重投一万次也是 403）、磁盘写失败。
  private static func isNetworkError(_ e: NSError) -> Bool {
    guard e.domain == NSURLErrorDomain else { return false }
    switch e.code {
    case NSURLErrorNetworkConnectionLost,   // -1005 传到一半断了 —— 24 小时场景的本命
         NSURLErrorTimedOut,                // -1001
         NSURLErrorNotConnectedToInternet,  // -1009
         NSURLErrorCannotConnectToHost,     // -1004
         NSURLErrorCannotFindHost,          // -1003
         NSURLErrorDNSLookupFailed,         // -1006
         NSURLErrorDataNotAllowed,          // -1020 蜂窝被系统/用户限了
         NSURLErrorInternationalRoamingOff, // -1018
         -997:                              // BackgroundSessionWasDisconnected
      return true
    default:
      return false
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

  /// 一个任务收尾（无论成功失败）。`active` 减一，然后判「整批是不是都到终态了」。
  ///
  /// 注意：**自重投不走这里**。重建任务是一换一，`active` 不变、批次没结束，
  /// 在这里减一就会让 `terminal && active <= 0` 提前成立、弹出假的「下完了」。
  private func completeOne() {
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
      // 由 [reviveOrphans] 重建 task（系统还认得的那些会被 [reattach] 接回去）。
      if it.state == "running" {
        items[it.id]?.state = "queued"
        // 新进程可以再用一次**落盘**的续传令牌（`resumed` 表达的是「本进程已用掉」）。
        // 连续失败计数也归零：那是「这一次连着断了多少回」，不跨进程累计。
        items[it.id]?.resumed = false
        items[it.id]?.resumedFrom = 0
        items[it.id]?.netTries = 0
        // `tries`（总次数）**不清零**：它是跨进程的粗闸，清了就变成无限重投。
      }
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
