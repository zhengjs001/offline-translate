import ObjectiveC
import UIKit

/// 接管 `application(_:handleEventsForBackgroundURLSession:completionHandler:)`。
///
/// ## 为什么必须接管
///
/// 系统把后台下载的事件交还 App 时，只走这一个 UIApplicationDelegate 方法。
/// 不实现它，下载虽然下完了，但系统不知道我们处理完了 —— 真机上的表现是
/// 「后台下好了，界面一直停在旧进度」，而且本地复现不了。
///
/// ## 为什么是运行时接管，而不是文档里让宿主加一行
///
/// 这是 SDK：客户按「零配置集成」接进来，多要求一行代码就多一个忘加的机会，
/// 而且忘了**不会编译报错**，只会后台下载不回调。所以由我们补上。
///
/// 但也不能硬抢：客户可能自己也有后台上传/下载（甚至已经实现了这个方法）。
/// 所以分两种情况：
///   * 宿主**没实现** → `class_addMethod` 补一个；
///   * 宿主**已实现** → 暂存原 IMP，换成我们的，转发时按 identifier 分流：
///     不是我们的会话就原样交回给宿主，宿主的行为一点不变。
final class BgAppDelegateHook {
  private static var installed = false
  private static var originalIMP: IMP?

  private static let sel = #selector(
    UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:))

  static func install() {
    guard !installed else { return }
    guard let delegate = UIApplication.shared.delegate else {
      DiagLog.Warn("bg: 没有 app delegate，跳过 handleEvents 接管")
      return
    }
    let cls: AnyClass = type(of: delegate)
    installed = true

    let types = "v@:@@@?"
    let imp = unsafeBitCast(handleEventsIMP, to: IMP.self)

    if let method = class_getInstanceMethod(cls, sel) {
      originalIMP = method_getImplementation(method)
      method_setImplementation(method, imp)
      DiagLog.Info("bg: handleEvents 已接管（宿主原本实现，保留转发）")
    } else {
      class_addMethod(cls, sel, imp, types)
      DiagLog.Info("bg: handleEvents 已接管（宿主未实现，已补上）")
    }
  }

  /// 真正的实现。
  ///
  /// 我们的会话：把 completion 交给 `BgSession`，由它等所有事件交付完再调
  /// （`urlSessionDidFinishEvents`）。宿主那边的 completion 不能碰 ——
  /// 传空块是刻意的：identifier 是我们的，宿主对自己的下载无事可做。
  ///
  /// 别人的会话：原样转发给宿主原来的实现，一点不改。
  fileprivate static func dispatch(
    target: AnyObject,
    app: UIApplication,
    identifier: String,
    completion: @escaping () -> Void
  ) {
    let forwarded: (UIApplication, String, @escaping () -> Void) -> Void = { a, i, c in
      guard let imp = BgAppDelegateHook.originalIMP else { return }
      typealias Fn = @convention(c) (AnyObject, Selector, UIApplication, String, @escaping () -> Void) -> Void
      unsafeBitCast(imp, to: Fn.self)(target, BgAppDelegateHook.sel, a, i, c)
    }

    if identifier == BgSession.sessionId {
      BgSession.shared.handleEvents(identifier: identifier, completion: completion)
      // 宿主如果也实现了，这里给个空块而不是 completion：同一个 completion
      // 被调两次会崩（"Completion handler called twice"）。
      if BgAppDelegateHook.originalIMP != nil { forwarded(app, identifier, {}) }
      return
    }

    if BgAppDelegateHook.originalIMP != nil {
      forwarded(app, identifier, completion)
    } else {
      completion()
    }
  }
}

/// C 函数形态的 IMP（`@convention(c)` 才能塞进 `class_addMethod`）。
private let handleEventsIMP: @convention(c) (
  AnyObject, Selector, UIApplication, String, @escaping () -> Void
) -> Void = { target, _, app, identifier, completion in
  BgAppDelegateHook.dispatch(
    target: target, app: app, identifier: identifier, completion: completion)
}
