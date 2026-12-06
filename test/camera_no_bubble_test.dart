import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/features/shared/shot_overlay.dart';

/// 「实拍照片上不许出现黑色气泡」（TC-CM-26）。
///
/// 真机反馈：拍照翻译结果出来时，书页封面上压着四个深色圆角块（译文字块），
/// 把标题和正文都盖住了 —— 用户的原话是「气囊不要出现」。
///
/// 根因是**提交顺序**：译文拿到后先把 `_blocks` 提交上屏，再去等「原地替换」
/// 的像素渲染；渲染要几百毫秒到几秒，这段窗口里逐块胶囊就糊在原图上，渲染
/// 失败时更是永久留着。现在改成渲染完成后一次性提交，并且拍照页**不再挂**
/// 逐块胶囊层：译文只有「画进图里」这一种呈现方式。
void main() {
  testWidgets('TC-CM-26a 拍摄后全过程（含识别中）不出现逐块气泡', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();
    final nav = (tester.element(find.byType(Navigator)) as StatefulElement).state as NavigatorState;
    nav.pushNamed(AppRoutes.camera);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pump();

    // 逐帧走完整条识别链路：任何一帧都不许出现逐块胶囊。
    // 这里不用 pumpAndSettle —— 识别期间扫描动效是无限循环，永远等不到静止。
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.byType(ShotPillLayer),
        findsNothing,
        reason: '第 ${i * 100}ms 出现了逐块译文气泡：它会把照片原文整片盖住',
      );
    }
  });

  test('TC-CM-26b 拍照页源码里不得再引用逐块气泡层', () {
    // 行为测试挡不住「又把 ShotPillLayer 挂回去」这种回退（测试环境的识别
    // 永远拿不到 blocks，挂没挂都一样是 findsNothing），所以直接看源码。
    final src = File('packages/kunjingai_offline_translate/lib/src/features/camera/camera_page.dart').readAsStringSync();
    expect(
      src.contains('ShotPillLayer'),
      isFalse,
      reason: '拍照页重新挂上逐块气泡层 = 黑块盖住书页原文的 bug 回来了',
    );
  });
}
