import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';

/// 语种选择弹窗布局回归：
/// 1) 搜索结果变少时卡片顶边不能跳（以前居中导致顶边下移）；
/// 2) 软键盘弹出时卡片底部要让开键盘，结果不能被盖住。
Widget _app({required double keyboardInset}) {
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: const [
      AppStringsDelegate(),
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppStrings.supportedLocales,
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(400, 800),
        viewInsets: EdgeInsets.only(bottom: keyboardInset),
      ),
      child: Scaffold(
        body: LangPicker(
          title: '选择目标语言',
          currentCode: 'zh-CN',
          onSelected: (_) {},
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('筛选后卡片顶边不动，只缩短高度', (tester) async {
    await tester.pumpWidget(_app(keyboardInset: 0));

    final before = tester.getRect(find.byKey(const Key('lang-picker-card')));
    await tester.enterText(find.byType(TextField), '菲');
    await tester.pump();
    final after = tester.getRect(find.byKey(const Key('lang-picker-card')));

    expect(after.top, closeTo(before.top, 1));
    expect(after.height, lessThan(before.height));
    expect(find.text('菲律宾语'), findsOneWidget);
  });

  testWidgets('软键盘弹出时卡片底边不越过键盘上沿，结果仍可见', (tester) async {
    const keyboard = 300.0;
    await tester.pumpWidget(_app(keyboardInset: keyboard));

    var card = tester.getRect(find.byKey(const Key('lang-picker-card')));
    expect(card.top, closeTo(88, 1));
    expect(card.bottom, lessThanOrEqualTo(800 - keyboard + 1));

    await tester.enterText(find.byType(TextField), '菲');
    await tester.pump();

    card = tester.getRect(find.byKey(const Key('lang-picker-card')));
    expect(card.top, closeTo(88, 1));
    expect(card.bottom, lessThanOrEqualTo(800 - keyboard + 1));

    final result = tester.getRect(find.text('菲律宾语'));
    expect(result.bottom, lessThanOrEqualTo(800 - keyboard + 1));
  });
}
