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
/// 这里用零时长 PageRouteBuilder 1:1 复刻该行为：底部 Tab、顶栏返回、首页六宫格
/// 等所有导航共用同一条路由，避免 MaterialPageRoute 在 Android 上默认的
/// 「新页从右往左滑入」让平级 Tab 切换 / 返回看起来像进入下一级页面。
class InstantPageRoute<T> extends PageRouteBuilder<T> {
  InstantPageRoute({required Widget page, super.settings})
      : super(
          pageBuilder: (_, _, _) => page,
          transitionsBuilder: (_, _, _, child) => child,
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        );
}
