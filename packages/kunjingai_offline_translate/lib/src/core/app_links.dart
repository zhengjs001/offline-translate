/// 对外协议链接（唯一入口）。
///
/// 应用内「关于」页、以及各应用商店提审时填写的隐私政策 URL 都从这里取，
/// 换域名/换文档只改这一处，避免商店填的和 App 里跳的不是同一个页面。
///
/// 备案与合规要求（国内 6 家 + Google Play / App Store 都会查）：
/// - 必须公网可直接访问，不需要登录、不弹下载、不是 PDF；
/// - 页面内要写明 App 名称、运营主体、生效日期、收集的信息与权限；
/// - 用 https（iOS ATS 与 Play 都偏好 https，http 偶被判不合规）。
class AppLinks {
  const AppLinks._();

  /// 隐私政策（个人信息保护）
  static const String privacy = 'https://cdn2.dhefeng.com/share/privacy.html';

  /// 用户协议（服务条款）
  static const String terms = 'https://cdn2.dhefeng.com/share/terms.html';

  /// 客服 / 个人信息保护联系邮箱
  static const String supportEmail = '383990061@qq.com';

  /// 当前协议版本。改协议内容时同步升这里：已同意过的用户会再弹一次同意页，
  /// 这是《个人信息保护法》「变更处理目的需重新取得同意」的落地方式。
  static const String consentVersion = '2026-12-02';
}
