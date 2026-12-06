import 'package:flutter/widgets.dart';

import '../app/routes.dart';
import 'about/about_page.dart';
import 'about/contact_page.dart';
import 'camera/camera_page.dart';
import 'consent/consent_page.dart';
import 'face/face_page.dart';
import 'history/history_detail_page.dart';
import 'history/history_page.dart';
import 'home/home_page.dart';
import 'listen/listen_page.dart';
import 'me/me_page.dart';
import 'noise/noise_page.dart';
import 'resources/resources_page.dart';
import 'text/text_page.dart';

/// SDK 自带的路由名 → 页面表。
///
/// 为什么必须自带：跳转如果只走 `Navigator.pushNamed`，客户就得在 MaterialApp
/// 上配 `onGenerateRoute`，漏配的后果是**点第一个格子就抛「Could not find a
/// generator for route」**——又一个「漏了才崩」的坑，而且我们没真机时根本发现不了。
/// 有了这张表，SDK 内部跳转一律直接构造页面，客户一行路由代码都不用写；
/// 宿主自己的命名路由（登录墙、首页、带参数的详情）照样不受影响。
///
/// 这张表只覆盖 SDK 自己的 13 个屏幕。表里没有的 route 返回 null，
/// 由调用方回落到 `pushNamed`（宿主自定义页走那条路）。
Widget? kunjingAiPageOf(String route) => switch (route) {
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
      _ => null,
    };
