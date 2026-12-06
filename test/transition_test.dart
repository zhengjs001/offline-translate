import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/router.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/host_routes.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';

/// 原型 go(id) 通过切换 .screen.active 瞬时换屏，没有任何转场动画。
/// 回归：防止误改回 MaterialPageRoute（Android 默认新页从右往左滑入），
/// 导致底部 Tab 平级切换 / 顶栏返回看起来像「进入下一级页面」。
Future<void> pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: AppState()));
  await tester.pump();
}

void main() {
  test('12 条路由全部瞬时换屏，进出动画时长均为 0', () {
    const names = [
      AppRoutes.home, HostRoutes.noise, HostRoutes.me,
      AppRoutes.listen, AppRoutes.text, AppRoutes.face, AppRoutes.camera,
      AppRoutes.resources, AppRoutes.history, AppRoutes.historyDetail,
      HostRoutes.about, HostRoutes.contact,
    ];
    for (final name in names) {
      final route = AppRouter.onGenerateRoute(RouteSettings(name: name));
      expect(route, isA<InstantPageRoute>(), reason: name);
      final instant = route! as InstantPageRoute;
      expect(instant.transitionDuration, Duration.zero, reason: name);
      expect(instant.reverseTransitionDuration, Duration.zero, reason: name);
    }
  });

  testWidgets('底部 Tab / 六宫格切换后单帧即完成换屏，无滑动中间态', (tester) async {
    await pumpApp(tester);
    expect(find.text('同声听译'), findsOneWidget);

    // 底部第二个 Tab：白噪音页
    await tester.tap(find.text('白噪音'));
    await tester.pump();
    expect(find.text('定时关闭'), findsOneWidget);
    expect(find.text('同声听译'), findsNothing);

    // 回首页后由六宫格进入二级页（历史记录）
    await tester.tap(find.text('首页'));
    await tester.pump();
    expect(find.text('同声听译'), findsOneWidget);
    await tester.tap(find.text('历史记录'));
    await tester.pump();
    expect(find.text('暂无翻译记录，完成翻译后会保存在这里'), findsOneWidget);
    expect(find.text('定时关闭'), findsNothing);
  });
}
