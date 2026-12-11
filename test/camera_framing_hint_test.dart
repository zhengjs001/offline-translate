import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/features/camera/camera_page.dart';

/// 取景态引导「文字对准参考线」回归。
///
/// 取景态要真机 CameraController 才能进，widget 测试泵不出来，所以：
/// 1) 直接断言中英文案存在且逐字正确（防译文丢失 / 打错）；
/// 2) 单独 pump [CameraFramingHint] 验证它能渲染出这句话；
/// 3) 钉住 2026-12-10 真机改版的三条要求：**没有方框也没有橙线**、文字压在参考线上、
///    字号 10（17 → 12 → 10，用户压了三轮）。
///    方框回来了或字号涨回去，用户会再提一次同样的反馈。
void main() {
  test('camera.framingHint 中英文案存在且正确', () {
    expect(AppStrings(const Locale('zh')).t('camera.framingHint'), '文字对准参考线');
    expect(
      AppStrings(const Locale('en')).t('camera.framingHint'),
      'Align text with the guide lines',
    );
  });

  testWidgets('只剩一行字：既没有方框，也没有橙线', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: [
        AppStringsDelegate(),
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppStrings.supportedLocales,
      home: Scaffold(body: CameraFramingHint()),
    ));

    // 方框必须没了：旧实现是带 Border 的 Container，现在整棵树里不该再有 Border。
    final bordered = tester
        .widgetList<Container>(find.byType(Container))
        .where((c) => c.decoration is BoxDecoration &&
            (c.decoration! as BoxDecoration).border != null);
    expect(bordered, isEmpty, reason: '用户要求删除红框，不能再有描边容器');

    // 橙线也必须没了：任何带纯色填充的 Container 都算违规（那就是一根线/一块色带）。
    final filled = tester
        .widgetList<Container>(find.byType(Container))
        .where((c) =>
            (c.decoration is BoxDecoration &&
                (c.decoration! as BoxDecoration).color != null) ||
            c.color != null);
    expect(filled, isEmpty, reason: '用户要求橙线也去掉：这块只剩文字，不许有填充或色带');

    expect(find.text('文字对准参考线'), findsOneWidget);
  });

  testWidgets('引导字号是 10（17/12 都会盖住要拍的正文）', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: [
        AppStringsDelegate(),
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppStrings.supportedLocales,
      home: Scaffold(body: CameraFramingHint()),
    ));

    final text = tester.widget<Text>(find.text('文字对准参考线'));
    expect(text.style?.fontSize, CameraFramingHint.fontSize);
    // 10 是用户第三轮压下来的下限（17 → 12 → 10）。谁把它调回 12/17 就是回归。
    expect(CameraFramingHint.fontSize, 10);
  });

  testWidgets('CameraFramingHint 渲染出引导文案（中）', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: [
        AppStringsDelegate(),
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppStrings.supportedLocales,
      home: Scaffold(body: CameraFramingHint()),
    ));

    expect(find.text('文字对准参考线'), findsOneWidget);
  });

  testWidgets('CameraFramingHint 跟随界面语言切英文', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('en'),
      localizationsDelegates: [
        AppStringsDelegate(),
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppStrings.supportedLocales,
      home: Scaffold(body: CameraFramingHint()),
    ));

    expect(find.text('Align text with the guide lines'), findsOneWidget);
    expect(find.text('文字对准参考线'), findsNothing);
  });
}
