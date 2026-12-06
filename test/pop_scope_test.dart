import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';

/// 系统返回键 / 返回手势必须和顶部返回箭头一致：都过保存确认。
///
/// 2026-12-05 用户问「所有的返回弹窗都改了吗？」时查出的不一致：
/// 听译页和面对面页有 `PopScope`，拍照页和文字页没有 —— 同一台机器上
/// 点箭头会弹「保存本次翻译？」，侧滑就直接走人，未保存的翻译静默丢失。
///
/// 这两条不是测「能不能弹」，是测**两条返回路径走同一套逻辑**：
/// 触发方式用 `handlePopRoute()`（等价于 Android 实体返回键与侧滑手势
/// 最终调用的那个入口），断言弹窗上树、页面没被 pop。
void main() {
  Future<void> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();
  }

  /// 固定步进等 UI 稳定。
  ///
  /// 拍照页识别期间有一条**无限循环**的扫描动效，`pumpAndSettle` 永远等不到
  /// 「静止」，只能按帧推进（与 p0_regression_test 的 `_pumpFrames` 同因）。
  Future<void> frames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('TC-CM-28：拍照页系统返回键也要弹保存确认', (tester) async {
    await pumpApp(tester);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 拍一张：测试环境无相机，走内置示例图，目的是把 `_shot` 置真。
    await tester.tap(find.byKey(const Key('camera-preview')));
    await frames(tester, 12);

    // 系统返回键 / 侧滑手势。
    await tester.binding.handlePopRoute();
    await frames(tester);

    expect(find.text('保存本次翻译？'), findsOneWidget,
        reason: '系统返回不能绕过保存确认');
    expect(find.byKey(const Key('camera-preview')), findsOneWidget,
        reason: '弹窗期间页面不能被 pop 掉');

    // 选「不保存」离开。
    await tester.tap(find.text('不保存'));
    await frames(tester, 12);
    expect(find.byKey(const Key('camera-preview')), findsNothing,
        reason: '确认后应离开拍照页');

    // 收尾：提示条 / 路由动画的定时器不放完会被 !timersPending 判死。
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('TC-TX-15：文字页系统返回键也要弹保存确认', (tester) async {
    await pumpApp(tester);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await tester.enterText(find.byType(TextField), 'Hello world');
    await tester.pump();

    await tester.binding.handlePopRoute();
    await frames(tester);

    expect(find.text('保存本次翻译？'), findsOneWidget,
        reason: '系统返回不能绕过保存确认');
    expect(find.byType(TextField), findsOneWidget, reason: '弹窗期间页面不能被 pop 掉');

    await tester.tap(find.text('不保存'));
    await frames(tester, 12);
    expect(find.byType(TextField), findsNothing, reason: '确认后应离开文字页');

    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('TC-TX-16：文字页没输入内容时系统返回直接离开（不该多问一句）',
      (tester) async {
    await pumpApp(tester);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await tester.binding.handlePopRoute();
    await frames(tester);

    expect(find.text('保存本次翻译？'), findsNothing,
        reason: '没有可保存的内容就不该弹窗');
    expect(find.byType(TextField), findsNothing, reason: '应直接离开');

    await tester.pump(const Duration(seconds: 2));
  });
}

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}
