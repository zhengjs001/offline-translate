import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/features/camera/camera_page.dart';

/// 取景态引导「文字对准参考线」回归。
///
/// 取景态要真机 CameraController 才能进，widget 测试泵不出来，所以：
/// 1) 直接断言中英文案存在且逐字正确（防译文丢失 / 打错）；
/// 2) 单独 pump [CameraFramingHint] 验证它能渲染出这句话。
void main() {
  test('camera.framingHint 中英文案存在且正确', () {
    expect(AppStrings(const Locale('zh')).t('camera.framingHint'), '文字对准参考线');
    expect(
      AppStrings(const Locale('en')).t('camera.framingHint'),
      'Align text with the guide lines',
    );
  });

  testWidgets('CameraFramingHint 是橙色描边空框，不是深色胶囊', (tester) async {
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

    final frame = tester.widget<Container>(
      find.byKey(const Key('camera-framing-hint-frame')),
    );
    final decoration = frame.decoration! as BoxDecoration;
    expect(decoration.color, isNull, reason: '框内必须透明，不能盖住取景画面');
    final border = decoration.border! as Border;
    expect(border.top.color, CameraFramingHint.borderColor);
    expect(border.top.width, CameraFramingHint.borderWidth);
    expect(border.bottom.color, CameraFramingHint.borderColor);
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
