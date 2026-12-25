import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/router.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/host_routes.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';

/// 转场规则（16:40 定稿）：
///   * 平级切换（底部 Tab / 宿主首页与壳页）仍是零时长瞬时换屏 —— 原型 go(id)
///     切换 .screen.active，不该看起来像「进入下一级页面」；
///   * 二/三级页面（同传听译 / 面对面 / 文字 / 拍照 / 资源包 / 翻译记录 / 记录详情）
///     用 [SlidePageRoute]：新页从右往左滑入（260ms），返回从左往右滑出（240ms）。
Future<void> pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: AppState()));
  await tester.pump();
}

Offset offsetOf(WidgetTester tester) {
  final st = tester.widget<SlideTransition>(
    find.byType(SlideTransition).last,
  );
  return st.position.value;
}

void main() {
  test('平级路由仍瞬时；二/三级页面走 260/240ms 横向滑入滑出', () {
    const instantNames = [
      AppRoutes.home,
      HostRoutes.noise,
      HostRoutes.me,
      HostRoutes.about,
      HostRoutes.contact,
    ];
    for (final name in instantNames) {
      final route = AppRouter.onGenerateRoute(RouteSettings(name: name));
      expect(route, isA<InstantPageRoute>(), reason: name);
      final instant = route! as InstantPageRoute;
      expect(instant.transitionDuration, Duration.zero, reason: name);
      expect(instant.reverseTransitionDuration, Duration.zero, reason: name);
    }

    const slideNames = [
      AppRoutes.listen,
      AppRoutes.face,
      AppRoutes.text,
      AppRoutes.camera,
      AppRoutes.resources,
      AppRoutes.history,
      AppRoutes.historyDetail,
    ];
    for (final name in slideNames) {
      final route = AppRouter.onGenerateRoute(RouteSettings(name: name));
      expect(route, isA<SlidePageRoute>(), reason: name);
      final slide = route! as SlidePageRoute;
      expect(slide.transitionDuration, const Duration(milliseconds: 260), reason: name);
      expect(slide.reverseTransitionDuration, const Duration(milliseconds: 240), reason: name);
    }
  });

  testWidgets('底部 Tab 仍单帧切换，不出现滑动中间态', (tester) async {
    await pumpApp(tester);
    expect(find.text('同传听译'), findsOneWidget);

    await tester.tap(find.text('白噪音'));
    await tester.pump();
    expect(find.text('定时关闭'), findsOneWidget);
    expect(find.text('同传听译'), findsNothing);

    await tester.tap(find.text('首页'));
    await tester.pump();
    expect(find.text('同传听译'), findsOneWidget);
  });

  testWidgets('进入二级页：从右往左滑入；返回：从左往右滑出', (tester) async {
    await pumpApp(tester);

    // 六宫格进「翻译记录」：二级页
    await tester.tap(find.text('翻译记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final enterA = offsetOf(tester);
    expect(enterA.dx, inExclusiveRange(0.0, 1.0), reason: '新页应从右侧滑入（dx 在 0~1 之间）');
    await tester.pump(const Duration(milliseconds: 60));
    final enterB = offsetOf(tester);
    expect(enterB.dx, lessThan(enterA.dx), reason: '进入时应向左移动（dx 变小）');
    await tester.pumpAndSettle();
    expect(find.text('暂无翻译记录'), findsOneWidget);

    // 点顶栏返回：从右退场（dx 从小到大 = 往右滑出）
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final exitA = offsetOf(tester);
    expect(exitA.dx, greaterThan(0.0), reason: '返回时应往右滑出');
    await tester.pump(const Duration(milliseconds: 60));
    final exitB = offsetOf(tester);
    expect(exitB.dx, greaterThan(exitA.dx), reason: '返回时持续向右移动（dx 变大）');
    await tester.pumpAndSettle();
    expect(find.text('同传听译'), findsOneWidget);
  });

  testWidgets('系统关了动画（animator_duration_scale=0），二级页仍从右往左滑入、返回往右滑出', (tester) async {
    // 真机 1123456789ABCDEF 三个动画缩放都是 0：Flutter 会置 disableAnimations，
    // 默认 AnimationBehavior.normal 的控制器直接跳到终点，看起来就是「没有转场」。
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);

    await pumpApp(tester);

    await tester.tap(find.text('翻译记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final enter = offsetOf(tester);
    expect(enter.dx, inExclusiveRange(0.0, 1.0),
        reason: '关掉系统动画也必须从右侧滑入，不能瞬移');
    await tester.pump(const Duration(milliseconds: 60));
    expect(offsetOf(tester).dx, lessThan(enter.dx), reason: '持续向左移动');
    await tester.pumpAndSettle();
    expect(find.text('暂无翻译记录'), findsOneWidget);

    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final exitA = offsetOf(tester);
    expect(exitA.dx, greaterThan(0.0), reason: '返回时应往右滑出');
    await tester.pumpAndSettle();
    expect(find.text('同传听译'), findsOneWidget);
  });
}
