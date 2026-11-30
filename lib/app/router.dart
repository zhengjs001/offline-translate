import 'package:flutter/material.dart';

import '../features/about/about_page.dart';
import '../features/about/contact_page.dart';
import '../features/bt/bt_page.dart';
import '../features/camera/camera_page.dart';
import '../features/face/face_page.dart';
import '../features/history/history_detail_page.dart';
import '../features/history/history_page.dart';
import '../features/home/home_page.dart';
import '../features/listen/listen_page.dart';
import '../features/me/me_page.dart';
import '../features/noise/noise_page.dart';
import '../features/resources/resources_page.dart';
import '../features/text/text_page.dart';

/// 13 路由（03 §3.4.2 / §13.7）：12 屏 + 模拟系统蓝牙页 s-bt。
/// 二级页不显示底部 Tab（W3 在 shell 层控制）。
class AppRoutes {
  static const home = '/s-home';
  static const noise = '/s-noise';
  static const me = '/s-me';
  static const listen = '/s-listen';
  static const text = '/s-text';
  static const face = '/s-face';
  static const camera = '/s-camera';
  static const resources = '/s-resources';
  static const history = '/s-history';
  static const historyDetail = '/s-history-detail';
  static const about = '/s-about';
  static const contact = '/s-contact';
  static const bt = '/s-bt';
}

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
      AppRoutes.bt => const BtPage(),
      _ => const HomePage(),
    };
    return MaterialPageRoute(builder: (_) => page, settings: settings);
  }
}
