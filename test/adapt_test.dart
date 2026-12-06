import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/host_routes.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';

/// W5 多尺寸自适应复查（TC-AD-01/02/03）。
/// 在 4 种视口下遍历 13 路由，断言无 RenderFlex 溢出 / 布局异常；
/// 可滚动页滚到底，断言不抛异常（末尾安全余量由各页 bottom padding 保证）。
void main() {
  const viewports = <String, Size>{
    'small-360x640': Size(360, 640),
    'standard-390x844': Size(390, 844),
    'large-430x932': Size(430, 932),
    'landscape-844x390': Size(844, 390),
  };

  const routes = <String, String>{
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
  };

  for (final vp in viewports.entries) {
    for (final route in routes.entries) {
      testWidgets('TC-AD-01 ${vp.key} / ${route.key} 无溢出', (tester) async {
        tester.view.physicalSize = vp.value;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
        await tester.pump();
        await tester.pushNamedAndSettle(route.value);

        // 触发布局并收集异常；RenderFlex 溢出会以 FlutterError 抛出。
        final exception = tester.takeException();
        expect(exception, isNull, reason: '${vp.key}/${route.key} 布局异常: $exception');
      });
    }
  }

  for (final vp in viewports.entries) {
    testWidgets('TC-AD-02 ${vp.key} 可滚动页可滚到底', (tester) async {
      tester.view.physicalSize = vp.value;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
      await tester.pump();

      for (final route in [AppRoutes.home, HostRoutes.noise, AppRoutes.resources, AppRoutes.history]) {
        await tester.pushNamedAndSettle(route);
        final scrollables = find.byType(Scrollable);
        if (scrollables.evaluate().isNotEmpty) {
          await tester.scrollUntilVisible(
            find.byType(SizedBox).last,
            500,
            scrollable: scrollables.first,
            maxScrolls: 20,
          );
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull, reason: '$route 滚动异常');
      }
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
