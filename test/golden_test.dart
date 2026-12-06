import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/host_routes.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';

/// 12 屏 golden 基线（390×844，对齐原型手机视口）。
/// 生成：flutter test test/golden_test.dart --update-goldens
/// 这些 golden 只保证渲染不崩与结构稳定，不用于像素级比对（字体渲染差异）。
void main() {
  final routes = <String, String>{
    'home': AppRoutes.home,
    'noise': HostRoutes.noise,
    'me': HostRoutes.me,
    'listen': AppRoutes.listen,
    'text': AppRoutes.text,
    'face': AppRoutes.face,
    'camera': AppRoutes.camera,
    'resources': AppRoutes.resources,
    'history': AppRoutes.history,
    'history_detail': AppRoutes.historyDetail,
    'about': HostRoutes.about,
    'contact': HostRoutes.contact,
    'consent': HostRoutes.consent,
  };

  for (final entry in routes.entries) {
    testWidgets('golden: ${entry.key}', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
      await tester.pump();
      await tester.pushNamedAndSettle(entry.value);
      await expectLater(
        find.byType(OfflineTranslateApp),
        matchesGoldenFile('goldens/${entry.key}.png'),
      );
    });
  }
}

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}
