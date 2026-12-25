import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_config.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_theme.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';

/// 翻译主按钮（面对面「点击翻译」/ 文字翻译「翻译」）走 accentFg，
/// 与弹窗主按钮 primaryBg/primaryFg 解耦：awei 明黄底必须黑字，拍问薄荷绿底要白字。
void main() {
  Future<Palette> resolve(WidgetTester tester, KunjingAiConfig config) async {
    KunjingAiTheme.apply(config);
    late Palette p;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: config.brand.brightness ?? Brightness.light),
      home: Builder(
        builder: (context) {
          p = Tokens.of(context);
          return const SizedBox();
        },
      ),
    ));
    return p;
  }

  testWidgets('awei：翻译主按钮白字（客户指定），弹窗主按钮仍黑底黄字', (tester) async {
    final p = await resolve(
      tester,
      const KunjingAiConfig(
        brand: KunjingAiBrand(accent: Color(0xFFFFF100), brightness: Brightness.light),
        palette: KunjingAiPalette(
          primaryBg: Color(0xFF111111),
          primaryFg: Color(0xFFFFF100),
          accentFg: Color(0xFFFFFFFF),
        ),
      ),
    );
    expect(p.accent, const Color(0xFFFFF100));
    expect(p.accentFg, const Color(0xFFFFFFFF), reason: 'awei 按客户要求用白字');
    expect(p.primaryBg, const Color(0xFF111111));
    expect(p.primaryFg, const Color(0xFFFFF100), reason: '弹窗黑底黄字不受影响');
  });

  testWidgets('拍问：显式 accentFg 白字在 withAccent 后仍保留', (tester) async {
    final p = await resolve(
      tester,
      const KunjingAiConfig(
        brand: KunjingAiBrand(accent: Color(0xFF66D4AF), brightness: Brightness.dark),
        palette: KunjingAiPalette(
          primaryFg: Color(0xFFFFFFFF),
          accentFg: Color(0xFFFFFFFF),
        ),
      ),
    );
    expect(p.accentFg, const Color(0xFFFFFFFF));
    expect(p.primaryFg, const Color(0xFFFFFFFF));
  });

  testWidgets('未显式指定 accentFg 时回落到 onAccent 对比度判据', (tester) async {
    final p = await resolve(
      tester,
      const KunjingAiConfig(
        brand: KunjingAiBrand(accent: Color(0xFF2AA88F), brightness: Brightness.light),
      ),
    );
    expect(p.accentFg, p.onAccent);
  });
}
