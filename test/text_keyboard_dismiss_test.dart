import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';

/// 文字翻译页：点「翻译」必须把键盘收掉（build 28 真机反馈）。
///
/// 症状：输入框里打着字，点「翻译」→ 译文出来了，但键盘一直挂着，把译文区
/// 挡掉大半个屏幕，用户得再点一下空白处才看得见结果。
///
/// 这里只验「点翻译 → 键盘收起」这一个交互契约：输入留空走 toast 分支，
/// 不碰真实引擎（测试里没有 MLKit / 模型），行为与有输入时的第一帧一致。
void main() {
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  testWidgets('点翻译后键盘收起', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()..prepareReady();
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pumpAndSettle();

    // 进文字翻译页
    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget, reason: '没进到文字翻译页');

    // 聚焦输入框 → 键盘弹起
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue, reason: '聚焦后键盘应当弹起（前置条件）');

    // 点「翻译」
    await tester.tap(find.text('翻译').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(tester.testTextInput.isVisible, isFalse, reason: '点翻译后键盘必须收起');

    // toast 自带 1.8s 定时器，排干净避免 `!timersPending`。
    await tester.pump(const Duration(seconds: 2));
  });
}
