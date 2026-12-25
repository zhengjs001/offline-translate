import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_scaffold.dart';

import 'support/zh_app.dart';

/// B1 / B2：色板与顶栏。
///
/// 两条都不能破坏「客户什么都不配」时的现状 —— 那是 golden 的基线，也是译了么
/// 自家 App 的样子。所以这里同时钉住「配了生效」和「没配逐值不变」。
void main() {
  tearDown(() {
    KunjingAiTranslateKit.resetAppearance();
    KunjingAiRuntime.reset();
  });

  // ---- 追豆的 8 个值（实机截图采样，见方案 §3）----
  const zhuidou = KunjingAiPalette(
    bg: Color(0xFF000000),
    card: Color(0xFF191A1D),
    elevated: Color(0xFF202024),
    line: Color(0x00000000),
    t1: Color(0xFFFFFFFF),
    t2: Color(0xFFA4A4A6),
    t3: Color(0xFF6E6E70),
  );
  const zhuidouAccent = Color(0xFF68A6C5);

  group('B1 色板', () {
    test('不配时逐值等于设计基线（golden 因此不动）', () {
      final p = Palette.dark;
      expect(p.elevated, Tokens.darkPanel2, reason: 'elevated 缺省就是弹窗原来的那个色');
      expect(p.onAccent, const Color(0xFFFFFFFF), reason: '默认主色上原本就是白字');
      // merge 一个空 palette 也必须原样返回，一个字段都不许漂。
      final same = p.merge(const KunjingAiPalette());
      expect(same.bg, p.bg);
      expect(same.panel, p.panel);
      expect(same.panel2, p.panel2);
      expect(same.elevated, p.elevated);
      expect(same.line2, p.line2);
    });

    test('追豆的 7 个值原样生效，panel2 由 bg 提亮 8% 派生', () {
      final p = Palette.dark.merge(zhuidou);
      expect(p.bg, const Color(0xFF000000));
      expect(p.card, const Color(0xFF191A1D));
      expect(p.elevated, const Color(0xFF202024));
      expect(p.line, const Color(0x00000000));
      expect(p.line2, const Color(0x00000000), reason: '客户说不要分隔线，两处都不能留');
      expect(p.t1, const Color(0xFFFFFFFF));
      expect(p.t2, const Color(0xFFA4A4A6));
      expect(p.t3, const Color(0xFF6E6E70));

      // 胶囊 / 输入框的「内凹」底：不提参数，从 bg 提亮 8%。
      // #000000 → #141414，实测截图是 #141517，肉眼差 1 看不出来。
      // 提亮是按浮点分量算的（0.08 × 255 = 20.4），落到 8 位才是 #141414。
      expect(p.panel2.toARGB32(), 0xFF141414);
      // 顶栏 / 抽屉这些浮起面不能用 SDK 的深蓝黑，否则压在 #000000 页面上有色差。
      expect(p.panel, const Color(0xFF202024));
    });

    test('fill 直接作为 panel2 填充底（awei ai #EDEDE3），缺省仍按 bg 派生', () {
      final p = Palette.light.merge(const KunjingAiPalette(
        bg: Color(0xFFF4F5F7),
        card: Color(0xFFFFFFFF),
        fill: Color(0xFFEDEDE3),
      ));
      expect(p.panel2, const Color(0xFFEDEDE3), reason: '胶囊/输入框/译文区用客户给的填充色');

      // 不传 fill 时不改变既有派生规则（追豆 #000000 → #141414）
      final derived = Palette.dark.merge(const KunjingAiPalette(bg: Color(0xFF000000)));
      expect(derived.panel2.toARGB32(), 0xFF141414);
    });

    test('弹窗普通主按钮配色：默认跟随主色，色板可覆盖成黑底黄字（awei ai）', () {
      expect(Palette.light.primaryBg, Tokens.lightAccent);
      expect(Palette.light.primaryFg, const Color(0xFFFFFFFF));
      expect(Palette.dark.primaryBg, Tokens.darkAccent);

      final p = Palette.light.merge(const KunjingAiPalette(
        primaryBg: Color(0xFF111111),
        primaryFg: Color(0xFFFFF100),
      ));
      expect(p.primaryBg, const Color(0xFF111111));
      expect(p.primaryFg, const Color(0xFFFFF100));

      // 只换 main accent 时，默认的弹窗主按钮要跟着新主色与新前景色走；
      // 被客户显式覆盖过的则保持不动。
      final followed = Palette.light.withAccent(const Color(0xFF0A84FF));
      expect(followed.primaryBg, const Color(0xFF0A84FF));
      expect(followed.primaryFg, const Color(0xFFFFFFFF));
      final kept = p.withAccent(const Color(0xFF0A84FF));
      expect(kept.primaryBg, const Color(0xFF111111));
      expect(kept.primaryFg, const Color(0xFFFFF100));
    });

    test('只给一个字段时，其余保持基线（不是变黑也不是变透明）', () {
      final p = Palette.dark.merge(const KunjingAiPalette(t1: Color(0xFFEEEEEE)));
      expect(p.t1, const Color(0xFFEEEEEE));
      expect(p.bg, Tokens.darkBg);
      expect(p.card, Tokens.darkCard);
      expect(p.panel, Tokens.darkPanel, reason: '没给 bg，顶栏就不该跟着弹窗面走');
      expect(p.panel2, Tokens.darkPanel2);
      expect(p.t2, Tokens.darkT2);
    });

    test('主色上的字按对比度选：默认/ VUB 用白，追豆用深', () {
      // 白字对比度 2.8 是分界线，三条实测色值各在两侧：
      //   默认 #2AA88F 2.98 → 白字（改动前就是白字，基线不动）
      //   VUB #0A84FF 3.64 → 白字
      //   追豆 #68A6C5 2.76 → 深字（白字实测在户外看不清）
      expect(Palette.dark.onAccent, const Color(0xFFFFFFFF));
      expect(Palette.light.onAccent, const Color(0xFFFFFFFF));
      expect(
        Palette.dark.withAccent(const Color(0xFF0A84FF)).onAccent,
        const Color(0xFFFFFFFF),
      );
      expect(
        Palette.dark.withAccent(zhuidouAccent).onAccent,
        const Color(0xFF111111),
      );
      // awei #FEF02F 明黄：白字对比度约 1.2 → 深字（按钮黑字）
      expect(
        Palette.light.withAccent(const Color(0xFFFEF02F)).onAccent,
        const Color(0xFF111111),
      );
    });

    testWidgets('configure 传的色板能走到页面（Tokens.of 读的是全局配置）', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      KunjingAiTranslateKit.configure(palette: zhuidou, brand: const KunjingAiBrand(accent: zhuidouAccent));

      late Palette seen;
      await tester.pumpWidget(zhApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: Builder(builder: (ctx) {
          seen = Tokens.of(ctx);
          return const SizedBox.shrink();
        }),
      ));

      expect(seen.bg, const Color(0xFF000000));
      expect(seen.accent, zhuidouAccent);
      expect(seen.onAccent, const Color(0xFF111111));
    });
  });

  group('B2 顶栏三态', () {
    Future<void> pumpText(WidgetTester tester, KunjingAiTopNav mode) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      KunjingAiRuntime.state = AppState();
      KunjingAiTranslateKit.configure(chrome: KunjingAiChrome(topNav: mode));

      await tester.pumpWidget(zhApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: KunjingAiTranslateKit.wrap(child: const KunjingAiTextPage()),
      ));
      await tester.pump();
    }

    testWidgets('none：整条顶栏连同 52px 留白一起消失', (tester) async {
      await pumpText(tester, KunjingAiTopNav.none);

      expect(find.byType(ProtoTopNav), findsOneWidget);
      expect(
        tester.getSize(find.byType(ProtoTopNav)).height,
        0,
        reason: '客户自己画 AppBar 时，那 52px 会变成一条凭空多出来的空白',
      );
      expect(
        find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back'),
        findsNothing,
        reason: 'SDK 不该再画返回键',
      );
    });

    testWidgets('normal：保持原型的 52px 留白和方块返回键', (tester) async {
      await pumpText(tester, KunjingAiTopNav.normal);

      final height = tester.getSize(find.byType(ProtoTopNav)).height;
      // 12-25 原型对齐：52（顶）+ 10（底）+ 标题行高 ≈ 87。
      // 返回键改为 40×40 透明定位件（ProtoIconWidget 24px），不撑高 Stack，
      // 标题才能继续落在原型那一行上，不再凭空把顶栏拉高 40。
      expect(height, greaterThan(80));
      expect(
        find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back'),
        findsOneWidget,
      );
    });

    testWidgets('minimal：透明底、无分隔线，留白改「状态栏 + 8」', (tester) async {
      await pumpText(tester, KunjingAiTopNav.minimal);

      final height = tester.getSize(find.byType(ProtoTopNav)).height;
      // 测试环境没有状态栏 inset，所以是 8 + 10 + 32 = 50，比 normal 矮一截。
      expect(height, lessThan(60));
      expect(height, greaterThan(40));
    });
  });
}
