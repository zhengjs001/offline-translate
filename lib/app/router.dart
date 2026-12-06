import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

/// 「译了么」自己的路由装配。
///
/// 路径常量与 [InstantPageRoute] 都在 SDK 里（见
/// `packages/kunjingai_offline_translate/lib/src/app/routes.dart`）—— 六页内部
/// 到处 `pushNamed(AppRoutes.xxx)`，常量必须跟页面住一起。这里只负责把
/// 「路由名 → 页面实例」这张表装配起来，宿主因此可以自由决定自己的首页、
/// 登录墙、Tab 结构。
class AppRouter {
  static Route<dynamic>? onGenerateRoute(RouteSettings settings) {
    final Widget page = switch (settings.name) {
      AppRoutes.home => const HomePage(),
      AppRoutes.noise => const NoisePage(),
      AppRoutes.me => const MePage(),
      AppRoutes.listen => const ListenPage(),
      AppRoutes.text => const TextPage(),
      AppRoutes.face => const FacePage(),
      AppRoutes.camera => const CameraPage(),
      AppRoutes.resources => const ResourcesPage(),
      AppRoutes.history => const HistoryPage(),
      AppRoutes.historyDetail => const HistoryDetailPage(),
      AppRoutes.about => const AboutPage(),
      AppRoutes.contact => const ContactPage(),
      AppRoutes.consent => const ConsentPage(),
      _ => const HomePage(),
    };
    return InstantPageRoute(page: page, settings: settings);
  }
}
