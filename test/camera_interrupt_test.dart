import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';

/// 「加载中点拍摄 = 中断重拍」（TC-CM-25）。
///
/// 用户定的一条：扫描动效期间按拍摄，不能毫无反应（旧实现里 `_shoot` 开头
/// `if (_shot || _busy) return` 直接吞掉这次点击），要中断本次识别、立刻重拍。
///
/// 中断本身靠 `_runId` 丢弃在途结果：ML Kit 没有 abort，OCR 停不掉，只能
/// 「跑完但不上屏」。这里能守住的是**界面行为**——点一下就离开上一张，
/// 不会晚一步被旧结果覆盖回已拍态（真机上还要再走查一遍时序）。
void main() {
  testWidgets('TC-CM-25 已拍态（含识别中）点拍摄直接回空态', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 空态没有任何照片。
    expect(find.byType(Image), findsNothing);

    // 点预览区拍摄：测试环境没有相机通道，退回示例图，进入已拍态。
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget, reason: '拍摄后应出图');

    // 立刻再点「拍摄」——这一下就是「中断重拍」。
    await tester.tap(_btn('拍摄').last);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      find.byType(Image),
      findsNothing,
      reason: '点了拍摄却还停在上一张 —— 中断没生效或被在途结果盖回来了',
    );
  });
}

/// 按钮行里带指定文案的那颗按钮本体。
Finder _btn(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(GestureDetector),
    );

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}
