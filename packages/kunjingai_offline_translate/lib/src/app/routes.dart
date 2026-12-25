import 'package:flutter/material.dart';

/// SDK 的路由表：8 个屏幕的路径常量。
///
/// 为什么常量放 SDK、`onGenerateRoute` 放宿主：
///   1. SDK 里的每一页都要 `pushNamed(AppRoutes.xxx)`，常量必须在包内；
///   2. 但「路由名 → 页面」的装配要由宿主决定 —— 客户有自己的 Navigator、
///      自己的首页、自己的登录墙；SDK 硬塞一个 onGenerateRoute 只会打架。
/// 所以这里只给常量和瞬时路由，装配交给宿主的 router（译了么的是
/// `lib/app/router.dart`）。
///
/// 路径串刻意保持 `/s-xxx` 不变：通知点击、深链、历史存档里都落了这个前缀，
/// 改名字换不来任何好处，只会静默断掉老数据。
///
/// **这里只有 8 个屏幕**（首页 + 六个翻译能力页 + 历史详情）。
/// 白噪音 `/s-noise`、我的 `/s-me`、关于 `/s-about`、联系 `/s-contact`、
/// 协议 `/s-consent` **都不在 SDK 里**：那是译了么自家 App 的壳，属于宿主，
/// 常量在 `flutter_app/lib/app/host_routes.dart`。客户拿到的 SDK 里没有它们，
/// 也就不该有这些字符串。
class AppRoutes {
  static const home = '/s-home';
  static const listen = '/s-listen';
  static const text = '/s-text';
  static const face = '/s-face';
  static const camera = '/s-camera';
  static const resources = '/s-resources';
  static const history = '/s-history';
  static const historyDetail = '/s-history-detail';
}

/// 原型 go(id) 只是切换 .screen.active 的 display，换屏是瞬时的、无任何转场动画。
/// 这里用零时长 PageRouteBuilder 1:1 复刻该行为：底部 Tab 切换等平级导航共用
/// 同一条路由，避免 MaterialPageRoute 在 Android 上默认的转场把平级切换
/// 看起来像进入下一级页面。
///
/// 二/三级页面（同传听译 / 面对面 / 文字 / 拍照 / 资源包 / 翻译记录 / 记录详情）
/// 已改用 [SlidePageRoute]：新页从右往左进、返回时从左往右退（iOS push 手感）。
class InstantPageRoute<T> extends PageRouteBuilder<T> {
  InstantPageRoute({required Widget page, super.settings})
      : super(
          pageBuilder: (_, _, _) => page,
          transitionsBuilder: (_, _, _, child) => child,
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        );
}

/// 进入下一级页面的横向转场：**新页从右往左滑入，返回时从左往右滑出**。
///
/// 只给「点进去的下级页」用（见 [AppNav] 的 slideTargets）；底部 Tab / 首页
/// 替换这类平级切换继续走 [InstantPageRoute]，否则切 Tab 也会像进了新页面。
///
/// 返回时的方向由系统自动反转（`Navigator.pop` / 顶栏返回 / 手势返回 / 系统
/// 返回键都走 reverseTransitionDuration），不需要在页面里另写一套退出动画。
class SlidePageRoute<T> extends PageRouteBuilder<T> {
  SlidePageRoute({required Widget page, super.settings})
      : super(
          pageBuilder: (_, _, _) => page,
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            final curved = CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            );
            return SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(1, 0), // 屏幕右侧外 → 原位：从右往左
                end: Offset.zero,
              ).animate(curved),
              child: child,
            );
          },
          transitionDuration: const Duration(milliseconds: 260),
          reverseTransitionDuration: const Duration(milliseconds: 240),
        );

  /// 转场**不跟随系统的「动画时长缩放」开关**。
  ///
  /// Flutter 把安卓 `animator_duration_scale == 0`（开发者选项里关了动画、
  /// 或无障碍里开了「移除动画」）映射成 `disableAnimations`；默认的
  /// [AnimationBehavior.normal] 会让 AnimationController 直接跳到终点 ——
  /// 表现就是"二级页一闪就换好了"，产品要求的从右往左完全看不到。
  /// 真机（1123456789ABCDEF）三个动画缩放都是 0，正是这个现象。
  ///
  /// 产品明确要求二级页必须横向滑入/滑出，所以这里用 [AnimationBehavior.preserve]
  /// 让这一条转场照常播放；其它页面（抽屉、弹窗）仍按系统设置走。
  @override
  AnimationController createAnimationController() {
    return AnimationController(
      duration: transitionDuration,
      reverseDuration: reverseTransitionDuration,
      debugLabel: debugLabel,
      vsync: navigator!,
      animationBehavior: AnimationBehavior.preserve,
    );
  }
}
