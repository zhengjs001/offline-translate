import Flutter
import UIKit
import UserNotifications

/// `kunjingai/bg` 通道的 iOS 实现：下载保活 + 完成通知 + 通知点击回资源页。
///
/// ## 与安卓不是同一件事
///
/// 安卓那边是**前台服务**：把进程优先级从 cached 提到 foreground service，
/// 再持一把 PARTIAL_WAKE_LOCK，下载就能整夜跑。
///
/// iOS 没有等价物。`beginBackgroundTask` 只买到**几十秒**（`backgroundTimeRemaining`
/// 实测常在 30~180 s），到点系统就把进程挂起 —— 挂起期间 Dart isolate 冻住，
/// `HttpClient` 一个字节都读不到。想「真后台」只有一条路：把下载搬进
/// `URLSessionConfiguration.background`，由系统守护进程接管 —— 这件事已由
/// [BgSession] 落地（M2b），这里只留保活 + 通知。
///
/// 所以这里做的是**尽力而为的三件事**，不假装能后台下完 450 MB：
///   1. 用 `beginBackgroundTask` 争取宽限时间，短下载（几十 MB）切出去也能下完；
///   2. 宽限到点时在 `diag.log` 留一行 —— 现场只有这一行能解释「为什么停在 43%」；
///   3. 完成后发一条本地通知，点它回资源页。
///
/// 挂起后回到前台：Dart 侧的 `ModelDownloader` 自带 `stallTimeout`（30 s）+ Range
/// 续传，会从 `.part` 接着下，不会白费已经下好的几百 MB。
///
/// ## 通知为什么不显示进度
///
/// iOS 的 `UNNotificationContent` **没有进度条**，而且已经投递出去的通知**不能改内容**
/// （只能改未投递的请求）。做「假进度」要么每秒发一条新通知刷屏，要么发一条永远
/// 停在 0% 的假进度 —— 都比不发更糟。所以只在**完成时**发一条。
///
/// 授权用 `.provisional`（静默投递）：不弹系统授权框，通知直接进通知中心。
/// 为一条「下载好了」去打断用户点「允许」不划算。
public class BgBridge {
  /// 与安卓逐字一致（`KunjingAiPlugin.kt:59`）。Dart 侧只认字符串。
  static let channelName = "kunjingai/bg"
  /// 回调方向（原生 → Dart）：`file` 方法带 `{id, done, total, state, error}`。
  static let eventsName = "kunjingai/bg/events"

  /// 通知标识。用前缀而不是固定 id：以后要发别的通知时能按前缀批量撤。
  static let notifId = "kunjingai.download.done"
  /// 「正在后台下载」。与完成态分开两个 id：完成时只撤掉这一条，完成态留下。
  static let runningNotifId = "kunjingai.download.running"

  /// 通知携带的路由键。带 `kunjingai.` 前缀，宿主自己的通知绝不会撞。
  static let routeKey = "kunjingai.route"

  /// 点通知要落到的页面：**SDK 的常量值**（`AppRoutes.resources`），不是 "resources"。
  ///
  /// 安卓那边写的是 `HostApp.ROUTE_RESOURCES = "resources"`，Dart 侧 `pushNamed`
  /// 查不到这个裸名字，会落进宿主的兜底分支 —— 表现是「点了通知回首页」。
  /// iOS 直接给全名，Dart 侧 `AppNav` 的页面表认得它。
  static let routeResources = "/s-resources"

  private static var shared: BgBridge?
  private static var channel: FlutterMethodChannel?
  /// 回调方向通道（原生 → Dart）。**与 `kunjingai/bg` 分开**：那条通道已经被
  /// Dart 的 `DownloadForeground.installRouteChannel` 装了 handler，一个通道只能
  /// 一个 handler，再往同一条上装就把「点通知回资源页」顶掉了。
  private static var eventsChannel: FlutterMethodChannel?

  private var bgTask: UIBackgroundTaskIdentifier = .invalid
  private var pendingRoute: String?
  private static var askedAuthOnce = false
  private var lastPush = Date.distantPast
  private var lastPct = -1

  // MARK: - 剩余宽限时间（**不要直接 Int() 这个 API**）

  /// 还能在后台跑多少秒；**前台返回 -1**（表示「没有倒计时」，而不是「还剩 0 秒」）。
  ///
  /// ## 为什么必须包一层
  ///
  /// `UIApplication.backgroundTimeRemaining` 在**前台**返回 `DBL_MAX`（约 1.8e308），
  /// 不是 0、也不是负数 —— 这是 Apple 的约定。而 Swift 的 `Int(DBL_MAX)` 不是抛异常，
  /// 是**运行时 trap**：`EXC_BREAKPOINT / SIGTRAP`，进程当场死，连
  /// `DiagLog` 的 `queue.async` 都来不及落盘。
  ///
  /// 2026-12-07 首次在真机上跑通 M2b 后台下载时就是这么崩的：
  /// `Runner-2026-12-07-145114.ips` 栈顶正是 `BgBridge.handle(_:_:)`，
  /// `EXC_BREAKPOINT`、信号 `SIGTRAP`，而 `diag.log` 里一条 `bg.start` 都没有 ——
  /// 因为崩溃就发生在「拼那条日志字符串」的过程中。
  ///
  /// 表现极具迷惑性：**只要在前台点下载就必崩**，跟包大小、内存、网络全无关。
  /// 所以这个类里任何要展示宽限秒数的地方，一律走这里，禁止直接 `Int(...)`。
  static func bgRemainingSeconds() -> Int {
    let r = UIApplication.shared.backgroundTimeRemaining
    // 真·后台宽限实测在 30~180 s 量级；上界取 1e6 足够宽，又离 DBL_MAX 远得离谱。
    guard r.isFinite, r >= 0, r < 1_000_000 else { return -1 }
    return Int(r)
  }

  public static func register(messenger: FlutterBinaryMessenger) {
    let bridge = BgBridge()
    let ch = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in bridge.handle(call, result) }
    channel = ch
    // 只用来往回发，不需要 handler；建出来是为了持久持有（每次调用现建也行，
    // 但持有更省，且能避免「同一批事件各自建通道」的连接抖动）。
    eventsChannel = FlutterMethodChannel(name: eventsName, binaryMessenger: messenger)
    shared = bridge
    // 必须在启动早期就接管 delegate：冷启动点通知时，系统在
    // `didFinishLaunching` 之后立刻回调，晚一步就收不到这次点击了。
    NotificationRouter.install()
    DiagLog.Info("bg: 通道已注册（保活 + 完成通知；iOS 不支持长时后台下载）")
  }

  /// 把一个文件的进度 / 终态发给 Dart（由 `BgSession` 调）。
  ///
  /// 主线程调用：`FlutterMethodChannel.invokeMethod` 不能从任意后台队列直接进。
  static func emitFile(_ payload: [String: Any]) {
    guard let ch = eventsChannel else { return }
    ch.invokeMethod("file", arguments: payload)
  }

  /// 通知被点击 / 冷启动由通知拉起时，由 [NotificationRouter] 调进来。
  ///
  /// 与安卓同序：**先存 pending 兜底，再尽量推给 Dart**。冷启动时 Dart 的处理
  /// 函数还没装好，推过去会丢，得靠 `takePendingRoute` 取。
  static func deliver(route: String) {
    guard let bridge = shared else { return }
    bridge.pendingRoute = route
    channel?.invokeMethod("openRoute", arguments: ["route": route])
  }

  // MARK: - 通道

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "start":
      let args = call.arguments as? [String: Any] ?? [:]
      Self.ensureAuthOnce()
      let ok = beginTask()
      DiagLog.Info("bg.start ok=\(ok) 宽限=\(Self.bgRemainingSeconds())s "
        + "text=\(args["text"] as? String ?? "-")")
      // Dart 侧把它当「保活是否起来了」：false 只会让它下次 sync 重试，不影响下载。
      result(ok)

    case "update":
      noteProgress(call.arguments as? [String: Any] ?? [:])
      result(nil)

    case "stop":
      endTask()
      removeNotifications()
      DiagLog.Info("bg.stop")
      result(nil)

    // M2b：把「按文件下载」交给系统守护进程。参数是文件数组，不是单个文件 ——
    // 一次交一批，原生按队列串行/小并发下，Dart 侧只在回前台时对账。
    case "bgEnqueue":
      let files = (call.arguments as? [String: Any])?["files"] as? [[String: Any]] ?? []
      result(BgSession.shared.enqueue(files))

    case "bgCancel":
      // 带 ids = 只停这几个文件；不带 = 全停。用户暂停其中一个包时，
      // 其它包还在后台下，一刀切会把别人的进度一起废掉。
      let ids = (call.arguments as? [String: Any])?["ids"] as? [String] ?? []
      BgSession.shared.cancel(ids: ids)
      result(nil)

    case "finish":
      let text = (call.arguments as? [String: Any])?["text"] as? String ?? "资源已下载完成"
      endTask()
      BgBridge.postDone(text)
      result(nil)

    case "takePendingRoute":
      let r = pendingRoute
      pendingRoute = nil
      DiagLog.Info("bg.takePendingRoute -> \(r ?? "nil")")
      result(r)

    // 只有 iOS 有：自检页用来读「保活还剩多少秒 / 通知有没有被拒」。
    // 安卓那边没有这个方法，Dart 侧探不到就用默认值，不影响功能。
    case "bgState":
      var state: [String: Any] = [
        "running": bgTask != .invalid,
        // 走 helper：前台时原生值会是 DBL_MAX，原样吐给 Dart 会显示成一串天文数字。
        // -1 表示「在跑但没有倒计时」，Dart 侧据此换文案。
        "remaining": Double(Self.bgRemainingSeconds()),
        "notifications": Self.authText(),
      ]
      // M2b：把后台会话的队列与每文件进度一起吐给 Dart —— 回前台 / 冷启动对账用。
      // 合并而不是换一套返回结构，安卓侧没有这些键，Dart 判空即可。
      state.merge(BgSession.shared.snapshot()) { _, new in new }
      result(state)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 保活

  /// 申请宽限时间。返回 false 表示系统没给（电量极低 / 后台启动被限）。
  ///
  /// 一定要在主线程调：`beginBackgroundTask` 是 UIApplication 的 API。
  /// Flutter 的 MethodChannel handler 本来就在主线程，这里只是兜一手。
  private func beginTask() -> Bool {
    var ok = false
    let work = {
      if self.bgTask != .invalid {
        ok = true
        return
      }
      self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "kunjingai.download") { [weak self] in
        // 宽限到点：系统马上挂起进程。**.part 已经落盘**，回前台会续传，
        // 但用户看不到任何解释 —— 所以这一行必须留下。
        DiagLog.Warn("bg: 宽限到期，进程即将挂起（.part 保留，回前台续传）")
        self?.endTask()
      }
      ok = self.bgTask != .invalid
    }
    if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
    return ok
  }

  private func endTask() {
    let work = {
      guard self.bgTask != .invalid else { return }
      UIApplication.shared.endBackgroundTask(self.bgTask)
      self.bgTask = .invalid
    }
    if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
  }

  // MARK: - 通知

  /// `.provisional`：静默授权，不弹框。用户能收到、但不会被打断。
  ///
  /// 每进程只问一次（系统自己也会记住）。被用户在设置里关掉的话，
  /// `requestAuthorization` 会回 false，后面 `add` 也投不出去 —— 只记日志，不报错：
  /// 通知只是锦上添花，不能因为它让下载失败。
  static func ensureAuthOnce() {
    guard !askedAuthOnce else { return }
    askedAuthOnce = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .provisional]) { ok, err in
      DiagLog.Info("bg: 通知授权 provisional ok=\(ok) err=\(err?.localizedDescription ?? "-")")
    }
  }

  /// 进度只记日志，不画通知（iOS 做不到，见文件头）。
  ///
  /// 每 5% 或 5 秒记一行：`ModelDownloader` 每收一个 chunk 就会调 `update`，
  /// 原样落盘会把 2 MB 的日志在几分钟内写满一遍。
  private func noteProgress(_ args: [String: Any]) {
    let done = (args["done"] as? NSNumber)?.intValue ?? -1
    let total = (args["total"] as? NSNumber)?.intValue ?? -1
    let pct = (total > 0 && done >= 0) ? done * 100 / total : -1
    let now = Date()
    let due = lastPct < 0 || pct < 0 || pct - lastPct >= 5 ||
      now.timeIntervalSince(lastPush) >= 5
    guard due else { return }
    lastPct = pct
    lastPush = now
    let left = Self.bgRemainingSeconds()
    DiagLog.Info("bg.update \(pct >= 0 ? "\(pct)%" : "?") done=\(done)/\(total) "
      + "宽限剩=\(left < 0 ? "前台无倒计时" : "\(left)s")")
  }

  /// 标题用宿主自己的显示名（`CFBundleDisplayName`），不写死「译了么」——
  /// SDK 装进客户 App 时，通知里必须是客户的名字。
  private static func hostName() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
      ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
      ?? ""
  }

  /// 完成态通知：点它回资源页。
  static func postDone(_ text: String) {
    let content = UNMutableNotificationContent()
    content.title = hostName()
    content.body = text
    // 不响：用户可能在开会 / 半夜。安卓那边的渠道也是 IMPORTANCE_LOW（不发声）。
    content.userInfo = [Self.routeKey: Self.routeResources]

    let req = UNNotificationRequest(identifier: Self.notifId, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req) { err in
      if let e = err {
        DiagLog.Warn("bg: 完成通知投递失败 \(e.localizedDescription)")
      } else {
        DiagLog.Info("bg: 完成通知已投递")
      }
    }
  }

  /// 「正在后台下载」：切后台开始续下时发一条（决策 5：开始 + 完成各一条）。
  ///
  /// 与完成态用**不同 identifier**：完成时只撤这一条，完成态留着——
  /// 同一个 id 的话「撤掉下载中」会把「已完成」一起抹了。
  static func postStart(_ text: String) {
    let content = UNMutableNotificationContent()
    content.title = hostName()
    content.body = text
    content.userInfo = [Self.routeKey: Self.routeResources]
    let req = UNNotificationRequest(identifier: Self.runningNotifId, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req) { err in
      if let e = err {
        DiagLog.Warn("bg: 下载中通知投递失败 \(e.localizedDescription)")
      } else {
        DiagLog.Info("bg: 下载中通知已投递")
      }
    }
  }

  static func removeRunningNotification() {
    let center = UNUserNotificationCenter.current()
    center.removeDeliveredNotifications(withIdentifiers: [Self.runningNotifId])
    center.removePendingNotificationRequests(withIdentifiers: [Self.runningNotifId])
  }

  private func removeNotifications() {
    let center = UNUserNotificationCenter.current()
    center.removeDeliveredNotifications(withIdentifiers: [Self.notifId, Self.runningNotifId])
    center.removePendingNotificationRequests(withIdentifiers: [Self.notifId, Self.runningNotifId])
  }

  private static func authText() -> String {
    var text = "unknown"
    let sem = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().getNotificationSettings { s in
      switch s.authorizationStatus {
      case .authorized: text = "authorized"
      case .provisional: text = "provisional"
      case .denied: text = "denied"
      case .notDetermined: text = "notDetermined"
      case .ephemeral: text = "ephemeral"
      @unknown default: text = "unknown"
      }
      sem.signal()
    }
    // 自检页在主线程调用，这里最多等 2 秒 —— 拿不到就报 unknown，别把界面卡死。
    _ = sem.wait(timeout: .now() + 2)
    return text
  }
}

/// 通知点击的**代收**：只处理我们自己发的那条，其余原样转发给宿主原来的 delegate。
///
/// 为什么要代收而不是直接设成 delegate：SDK 装进客户 App 时，客户可能已经用
/// 别的推送 SDK（极光 / 个推 / Firebase）设过 delegate，我们一 `center.delegate = self`
/// 就把人家的通知回调全吞了 —— 表现为「接了我们的 SDK，人家推送点不开」。
/// 所以存一份 `previous`，不认识的通知逐字转发。
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NotificationRouter()

  private weak var previous: UNUserNotificationCenterDelegate?

  static func install() {
    let center = UNUserNotificationCenter.current()
    guard center.delegate !== shared else { return }
    shared.previous = center.delegate
    center.delegate = shared
    DiagLog.Info("bg: 通知 delegate 已接管")
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if let route = response.notification.request.content.userInfo[BgBridge.routeKey] as? String,
       !route.isEmpty {
      DiagLog.Info("bg: 点击通知 -> \(route)")
      BgBridge.deliver(route: route)
    }
    if let p = previous {
      p.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
    } else {
      completionHandler()
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let isOurs = notification.request.content.userInfo[BgBridge.routeKey] != nil
    if isOurs {
      // App 在前台：界面里本来就看得见下载状态，再弹一条是纯噪音。
      completionHandler([])
      return
    }
    if let p = previous {
      p.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
    } else {
      completionHandler([])
    }
  }
}
