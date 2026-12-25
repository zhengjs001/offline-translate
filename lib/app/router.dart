import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

import '../features/about/about_page.dart';
import '../features/about/contact_page.dart';
import '../features/consent/consent_page.dart';
import '../features/home/home_page.dart';
import '../features/me/me_page.dart';
import '../features/noise/noise_page.dart';
import '../features/shell/app_tab_bar.dart';
import 'host_routes.dart';

/// 「译了么」自己的路由装配。
///
/// 路径常量与 [InstantPageRoute] 都在 SDK 里（见
/// `packages/kunjingai_offline_translate/lib/src/app/routes.dart`）—— 翻译页内部
/// 到处 `pushNamed(AppRoutes.xxx)`，常量必须跟页面住一起。这里只负责把
/// 「路由名 → 页面实例」这张表装配起来。
///
/// **这张表里哪些页面归本 App、哪些归 SDK，是刻意分开的**：
///   * 归本 App：首页底栏、白噪音、我的、关于、联系、协议 —— 这些是译了么的产品，
///     客户拿到的 SDK 里没有它们（SDK 的页面表查不到这些路由，`AppNav` 会回落到
///     这里）；
///   * 归 SDK：听译 / 面对面 / 文字 / 拍照 / 资源包 / 历史 —— 那才是要卖的能力。
///
/// 首页内容仍是 SDK 的 `HomePage`（设备卡 + 六宫格），但它**不再自带底栏**，
/// 底栏由这里用 [withAppTabBar] 叠上去。
class AppRouter {
  static Route<dynamic>? onGenerateRoute(RouteSettings settings) {
    final Widget page = switch (settings.name) {
      AppRoutes.home => homePage(),
      HostRoutes.noise => const NoisePage(),
      HostRoutes.me => const MePage(),
      HostRoutes.about => const AboutPage(),
      HostRoutes.contact => const ContactPage(),
      HostRoutes.consent => const ConsentPage(),
      AppRoutes.listen => const ListenPage(),
      AppRoutes.text => const TextPage(),
      AppRoutes.face => const FacePage(),
      AppRoutes.camera => const CameraPage(),
      AppRoutes.resources => const ResourcesPage(),
      AppRoutes.history => const HistoryPage(),
      AppRoutes.historyDetail => const HistoryDetailPage(),
      // 兜底也走首页：宿主收到未知路由时不该白屏
      _ => homePage(),
    };
    // 二/三级页面从右往左滑入、返回从左往右退（SDK 同一份 slideTargets 口径）；
    // 首页 / 自己的壳页保持零时长瞬时切换，切 Tab 不像进下一级。
    return AppNav.slideTargets.contains(settings.name)
        ? SlidePageRoute(page: page, settings: settings)
        : InstantPageRoute(page: page, settings: settings);
  }

  /// 首页 = 宿主首页内容（12-25 改版）+ 本 App 的底栏。
  ///
  /// 独立成一个公开方法是因为「清空全部数据」后要回首页、原生通知点了要回首页，
  /// 这两处只有 route 名没有页面，得能拿到同一个组合。
  static Widget homePage() => withAppTabBar(const HostHomePage(), 0);
}
