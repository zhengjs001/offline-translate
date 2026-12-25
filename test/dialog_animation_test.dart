import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_config.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_theme.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';

/// 弹窗进出场动画：默认关闭，仅 dialogAnimation=true 时启用（拍问）。
const List<LocalizationsDelegate<dynamic>> _delegates = [
  AppStringsDelegate(),
  GlobalMaterialLocalizations.delegate,
  GlobalWidgetsLocalizations.delegate,
  GlobalCupertinoLocalizations.delegate,
];

void main() {
  tearDown(() => KunjingAiTheme.apply(const KunjingAiConfig()));

  Future<void> pumpHost(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: _delegates,
      supportedLocales: const [Locale('zh')],
      home: Builder(
        builder: (context) => ElevatedButton(
          onPressed: () => showProtoDialog<bool>(
            context: context,
            builder: (_) => ProtoDialog(
              title: '测试弹窗',
              okText: '知道了',
              onOk: () => Navigator.of(context).pop(true),
            ),
          ),
          child: const Text('打开弹窗'),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('默认无弹窗进出场动画', (tester) async {
    KunjingAiTheme.apply(const KunjingAiConfig());
    await pumpHost(tester);
    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();
    expect(find.text('测试弹窗'), findsOneWidget);
    expect(find.byKey(const Key('proto-dialog-animated-card')), findsNothing);
  });

  testWidgets('开启后进场和退场都有缩放淡入淡出', (tester) async {
    KunjingAiTheme.apply(const KunjingAiConfig(dialogAnimation: true));
    await pumpHost(tester);
    await tester.tap(find.text('打开弹窗'));

    // 进场中途：透明度和缩放都还没到 1（tap 只推进一帧，先起转场再推进 110ms）
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    final entering = tester.widget<Opacity>(
      find.byKey(const Key('proto-dialog-animated-card')),
    );
    expect(entering.opacity, greaterThan(0.0));
    expect(entering.opacity, lessThan(1.0), reason: '进场应有淡入');

    await tester.pumpAndSettle();
    expect(find.text('测试弹窗'), findsOneWidget);
    final settled = tester.widget<Opacity>(
      find.byKey(const Key('proto-dialog-animated-card')),
    );
    expect(settled.opacity, 1.0);

    // 退场中途：路由 animation 反向，透明度回落
    Navigator.of(tester.element(find.text('测试弹窗'))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    final exiting = tester.widget<Opacity>(
      find.byKey(const Key('proto-dialog-animated-card')),
    );
    expect(exiting.opacity, lessThan(1.0), reason: '退场应有淡出');

    await tester.pumpAndSettle();
    expect(find.text('测试弹窗'), findsNothing);
  });
  testWidgets('minimal 样式：大标题左对齐、无小字、右下纯文字绿色按钮', (tester) async {
    KunjingAiTheme.apply(const KunjingAiConfig(
      dialogStyle: KunjingAiDialogStyle.minimal,
      dialogAnimation: true,
    ));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: _delegates,
      supportedLocales: const [Locale('zh')],
      home: Builder(
        builder: (context) => ElevatedButton(
          onPressed: () => showProtoDialog<bool>(
            context: context,
            builder: (_) => ProtoDialog(
              title: '是否保存记录？',
              subtitle: '这是不该显示的小字',
              cancelText: '不保存',
              okText: '保存',
              onCancel: () => Navigator.of(context).pop(false),
              onOk: () => Navigator.of(context).pop(true),
            ),
          ),
          child: const Text('打开弹窗'),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();

    expect(find.text('是否保存记录？'), findsOneWidget);
    expect(find.text('这是不该显示的小字'), findsNothing, reason: 'minimal 不渲染副标题');
    expect(find.text('不保存'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);

    // 按钮是纯文字绿色（无底色容器）
    for (final label in ['不保存', '保存']) {
      final text = tester.widget<Text>(find.text(label));
      expect((text.style?.fontSize ?? 0), 16);
      expect(text.style?.color, const Color(0xFF2AA88F));
    }
  });

  testWidgets('显式 primaryFg 不被 withAccent 覆盖（拍问白字）', (tester) async {
    KunjingAiTheme.apply(const KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF66D4AF),
        brightness: Brightness.dark,
      ),
      palette: KunjingAiPalette(primaryFg: Color(0xFFFFFFFF)),
    ));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      home: Builder(
        builder: (context) => Text(
          'fg=${Tokens.of(context).primaryFg}',
          textDirection: TextDirection.ltr,
        ),
      ),
    ));
    expect(find.text('fg=${const Color(0xFFFFFFFF)}'), findsOneWidget);
  });

}
