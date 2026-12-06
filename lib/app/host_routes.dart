/// 「译了么」自己的路由名 —— **SDK 里没有这些常量**。
///
/// 白噪音、我的、关于、联系、协议这五页是译了么的 App 壳，已经从 SDK 搬到这里。
/// 路由串刻意保持原来的 `/s-xxx` 不变：通知、深链、以及用户手机里已存的偏好
/// 都落了这个前缀，改名换不来任何好处，只会静默断掉老数据。
///
/// 和 SDK 的 `AppRoutes` 是互补关系，不要合并：
///   * SDK 的 `AppRoutes` 只列「要卖的能力」（首页 + 六个翻译页 + 历史详情）；
///   * 这里的五个只对自家 App 成立，客户拿到的包里没有它们。
///
/// 两者能共存的关键在 `AppNav` 的回落：SDK 页面表查不到的路由名会走宿主的
/// `onGenerateRoute`，也就是 [AppRouter]（见 `lib/app/router.dart`）。
class HostRoutes {
  static const noise = '/s-noise';
  static const me = '/s-me';
  static const about = '/s-about';
  static const contact = '/s-contact';

  /// 首次启动的协议同意页（未同意前不允许进入主界面）。
  static const consent = '/s-consent';
}
