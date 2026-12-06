import 'package:flutter/widgets.dart';

import '../app/routes.dart';
import '../core/app_nav.dart';
import '../core/app_state.dart';

/// 客户「自己画首页、只 push 页面」时要用的屏幕名。
///
/// 不直接把 `/s-xxx` 字符串写进对外文档：那是 SDK 内部的路由名（通知点击、深链
/// 都落了它，改名会静默断老数据），客户不该依赖字面量。
enum KunjingAiScreen {
  listen(AppRoutes.listen),
  face(AppRoutes.face),
  text(AppRoutes.text),
  camera(AppRoutes.camera),
  resources(AppRoutes.resources),
  history(AppRoutes.history);

  const KunjingAiScreen(this.route);

  /// SDK 内部路由名（`open` 用）。
  final String route;
}

/// SDK 的进出与数据清理 —— 客户集成只需要这一个类。
///
/// **为什么需要「进」和「出」而不是让客户自己 `Navigator.push`**：
///   * 进：`AppNav` 要在跳转前过资源门控（听译 / 面对面缺包时先引导下载），
///     客户直接 push 会绕过它，进去看到的是一个空转的页面；
///   * 出：麦克风 / 相机 / 播报必须收尾，否则退出去以后还在采、还在念。
///
/// 客户若坚持自己 push（写法三），页面内所有按钮仍然走 SDK 自己的导航，
/// 所以「进」可以绕、「出」不能绕 —— `close()` 那一行必须留着。
class KunjingAiRouter {
  const KunjingAiRouter._();

  /// 进入某一屏。返回 false 表示没进去（iOS 不支持 / 被资源门控拦下 / 用户取消）。
  ///
  /// ```dart
  /// KunjingAiRouter.open(context, KunjingAiScreen.text);
  /// ```
  static Future<bool> open(
    BuildContext context,
    KunjingAiScreen screen, {
    bool replacement = false,
  }) {
    return AppNav.go(context, screen.route, replacement: replacement);
  }

  /// 带保存确认的返回。
  ///
  /// SDK 页面里的返回箭头本来就调它；客户自绘的「返回离线翻译首页」按钮也可以
  /// 直接用它，省得自己判断要不要弹「保存本次翻译？」。
  ///
  /// [from] 传当前屏：翻译页会据此判断有没有未保存内容（不传也行 —— 页面已经
  /// 在 `initState` 里自登记了）。
  static Future<bool> back(
    BuildContext context, {
    String? from,
    bool skipSaveConfirm = false,
  }) {
    return AppNav.back(context, from: from, skipSaveConfirm: skipSaveConfirm);
  }

  /// 退出离线翻译模块前调一次。**不动导航栈**，只做收尾：
  /// 停麦克风 / 停相机 / 停播报，并把未保存的内容静默存进历史。
  ///
  /// 不调它：麦克风一直被占着、当次录音文件不落盘。所以这是接入清单里的
  /// 必做项，不是「建议」。
  static Future<void> close() => AppNav.closeActive();

  /// 清空翻译历史（含拍照记录落盘的两张图）。
  ///
  /// 与 [clearResources] 分开：删 450 MB 模型没问题，但用户得重下半小时，
  /// 两个诉求不该共用一个按钮。
  static Future<void> clearHistory() => _state.clearHistory();

  /// 清空全部离线资源包。等文件真的删完才返回。
  static Future<void> clearResources() => _state.clearResources();

  static AppState get _state {
    final state = KunjingAiRuntime.state;
    if (state == null) {
      throw StateError('还没装配：请先 `await KunjingAiTranslateKit.initialize()`。');
    }
    return state;
  }
}
