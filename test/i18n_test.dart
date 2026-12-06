import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';

/// W3 i18n 回归：切换 English 后，不能只有「我的」页变英文。
Future<void> pumpApp(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
  await tester.pump();
}

void main() {
  testWidgets('切 English 后首页 / 底部导航 / 白噪音页文案同步切换', (tester) async {
    final state = AppState();
    await pumpApp(tester, state);

    // 中文基线
    expect(find.text('同声听译'), findsOneWidget);
    expect(find.text('首页'), findsOneWidget);

    state.setAppLang(AppLang.en);
    await tester.pumpAndSettle();

    // 首页六宫格 + 底部导航
    expect(find.text('Interpret'), findsOneWidget);
    expect(find.text('Face'), findsOneWidget);
    expect(find.text('Text'), findsOneWidget);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Packages'), findsOneWidget);
    expect(find.text('History'), findsOneWidget);
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Noise'), findsOneWidget);
    expect(find.text('Me'), findsOneWidget);
    expect(find.text('同声听译'), findsNothing);
    expect(find.text('首页'), findsNothing);

    // 切到底部第二个 Tab：白噪音页也应跟随界面语言
    await tester.tap(find.text('Noise'));
    await tester.pumpAndSettle();
    expect(find.text('White Noise'), findsWidgets);
    expect(find.text('Sleep Timer'), findsOneWidget);
    expect(find.text('Rain'), findsOneWidget);
    expect(find.text('雨声'), findsNothing);

    // 切回首页并还原中文
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    state.setAppLang(AppLang.zh);
    await tester.pumpAndSettle();
    expect(find.text('同声听译'), findsOneWidget);
    expect(find.text('首页'), findsOneWidget);
  });
}
