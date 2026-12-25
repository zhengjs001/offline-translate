import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';

/// 语种选择底部抽屉布局回归：
/// 1) 全宽停靠底部，最高 72% 屏高；
/// 2) 筛选后底边不动、顶边下移（不再是居中卡片顶边固定）；
/// 3) 软键盘弹起时底边贴键盘上沿，结果仍可见；
/// 4) 选中项 t1 加粗 + 对勾 t1，未选 t2 常规。
Future<void> _pumpPicker(
  WidgetTester tester, {
  required double keyboardInset,
  String currentCode = 'zh',
}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: const [
      AppStringsDelegate(),
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppStrings.supportedLocales,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        viewInsets: EdgeInsets.only(bottom: keyboardInset),
      ),
      child: child!,
    ),
    home: Scaffold(
      body: LangPicker(
        title: '选择目标语言',
        currentCode: currentCode,
        onSelected: (_) {},
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('抽屉全宽停靠底部，最高 72% 屏高', (tester) async {
    await _pumpPicker(tester, keyboardInset: 0);

    final card = tester.getRect(find.byKey(const Key('lang-picker-card')));
    expect(card.left, closeTo(0, 0.5));
    expect(card.right, closeTo(400, 0.5));
    expect(card.bottom, closeTo(800, 0.5));
    expect(card.height, closeTo(800 * 0.72, 0.5));
    expect(find.text('总共 ${Languages.available().length} 种语言'), findsOneWidget);
  });

  testWidgets('筛选后底边不动，顶边下移、高度变小', (tester) async {
    await _pumpPicker(tester, keyboardInset: 0);

    final before = tester.getRect(find.byKey(const Key('lang-picker-card')));
    await tester.enterText(find.byType(TextField), '菲律宾');
    await tester.pump();
    final after = tester.getRect(find.byKey(const Key('lang-picker-card')));

    expect(after.bottom, closeTo(before.bottom, 0.5));
    expect(after.top, greaterThan(before.top));
    expect(after.height, lessThan(before.height));
    expect(find.text('菲律宾语'), findsOneWidget);
    expect(find.text('匹配 1 / 共 ${Languages.available().length} 种'), findsOneWidget);
  });

  testWidgets('软键盘弹出时抽屉底边贴键盘上沿，结果仍可见', (tester) async {
    const keyboard = 300.0;
    await _pumpPicker(tester, keyboardInset: keyboard);

    var card = tester.getRect(find.byKey(const Key('lang-picker-card')));
    expect(card.bottom, closeTo(800 - keyboard, 0.5));
    expect(card.height, lessThanOrEqualTo(800 - keyboard + 0.5));

    await tester.enterText(find.byType(TextField), '菲律宾');
    await tester.pump();

    card = tester.getRect(find.byKey(const Key('lang-picker-card')));
    expect(card.bottom, closeTo(800 - keyboard, 0.5));
    expect(card.height, lessThan(800 - keyboard));
    expect(card.top, greaterThan(0));

    final result = tester.getRect(find.text('菲律宾语'));
    expect(result.bottom, lessThanOrEqualTo(800 - keyboard + 0.5));
  });

  testWidgets('选中项 t1 加粗 + 对勾 t1，未选 t2 常规', (tester) async {
    await _pumpPicker(tester, keyboardInset: 0);

    final p = Tokens.of(tester.element(find.byKey(const Key('lang-picker-card'))));

    final selected = tester.widget<Text>(find.text('中文'));
    expect(selected.style!.color, p.t1);
    expect(selected.style!.fontWeight, FontWeight.w600);

    final unselected = tester.widget<Text>(find.text('英语'));
    expect(unselected.style!.color, p.t2);
    expect(unselected.style!.fontWeight, FontWeight.w400);

    final checks = tester
        .widgetList<ProtoIconWidget>(find.byType(ProtoIconWidget))
        .where((w) => w.name == 'check')
        .toList();
    expect(checks, hasLength(1));
    expect(checks.single.color, p.t1);
  });
}
