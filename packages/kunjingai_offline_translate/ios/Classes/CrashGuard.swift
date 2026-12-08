import Foundation

/// 未捕获 ObjC 异常的最后一道记录。
///
/// **为什么需要**：iOS 这条线是「Windows 写代码 → CI 编译 → TestFlight 装机」，
/// 没有 Xcode 调试器、没有控制台。而最难受的一类崩溃是「Dart 平台通道回调里
/// 抛了 ObjC 异常，没人接」：它走
/// `objc_exception_throw → __cxa_throw → std::terminate → abort()`，
/// **Dart 侧的 try/catch 完全拦不到**（异常根本没经过 Dart），TestFlight 只给
/// 一堆「镜像 + 偏移」，连异常名都没有。
///
/// 现场就是 build 24 的拍照翻译：MLKit 找不到 OCR 模型资源时
/// `+[NSException raise:format:]`，App 秒退回桌面，`Documents/diag.log`
/// 一行都没留下 —— 最后是靠反汇编 Runner 二进制、把抛出点引用的 CFString
/// 解出来才知道是 `Invalid model path.`。这次把这条路补上。
///
/// 两点边界：
/// 1. 这里只能**记录**，不能阻止崩溃 —— `NSException` 已经越过 C++ 栈帧，
///    进程必死。价值在于下次同类问题能直接读到「异常名 + reason」。
/// 2. 必须走 [DiagLog.Fatal]（`queue.sync` + `synchronize`）：`queue.async`
///    那条还没出队，进程就没了。
enum CrashGuard {
  private static var installed = false

  static func install() {
    guard !installed else { return }
    installed = true
    // 闭包不捕获任何外部变量，才能当 C 函数指针用。
    NSSetUncaughtExceptionHandler { ex in
      let name = ex.name.rawValue
      let reason = ex.reason ?? "-"
      // callStackSymbols 是「镜像名 + 偏移」，没 dSYM 还原不了函数名；
      // 但 name/reason 通常已经足够定案，偏移留给 dSYM 对。
      let stack = ex.callStackSymbols.prefix(32).joined(separator: "\n")
      DiagLog.Fatal("native-exception \(name): \(reason)\n\(stack)")
    }
  }

  /// 「马上要做一段危险的原生调用」面包屑：配合上面的 handler 还原时序，
  /// 发生崩溃时日志尾部就是最后一步在做什么。
  static func breadcrumb(_ text: String) {
    DiagLog.Fatal("breadcrumb \(text)")
  }
}
