import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:sdk_demo/main.dart';
import 'package:sdk_demo/skins.dart';

/// demo 自身的冒烟测试。
///
/// 存在的唯一理由：**拦住「点了没反应」这类只在真机上才发现的错误**。
/// 真实踩过一次 —— AppBar 的按钮用了外层 `build` 的 `context` 调 `Navigator.of`，
/// 那个 context 在 `MaterialApp` 之上，找不到 Navigator，release 包不报错、
/// 点了就是没反应。这条测试在桌面上就能复现：点一下，断言新页面出现。
void main() {
  testWidgets('右上角 tune 能打开品牌调节页', (tester) async {
    // 不调 main()：那会跑 initialize()，widget 测试里没有原生通道。
    // 这里只验「宿主自己搭的壳 + SDK 的入口组件」能不能跳转。
    await tester.pumpWidget(const DemoApp());
    await tester.pumpAndSettle();

    expect(find.text('客户 App（空壳集成）'), findsOneWidget);
    expect(find.byIcon(Icons.tune), findsOneWidget);

    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();

    expect(find.text('品牌调节 · 自检'), findsOneWidget,
        reason: '点了没反应 —— 多半是 Navigator.of 用了 MaterialApp 之上的 context');
    // 面板里该有的几个控件
    expect(find.text('字号刻度 fontScale'), findsOneWidget);
    expect(find.byIcon(Icons.fact_check_outlined), findsOneWidget);
  });

  testWidgets('六宫格六项都在，且不依赖宿主配路由', (tester) async {
    await tester.pumpWidget(const DemoApp());
    await tester.pumpAndSettle();

    for (final label in ['同传听译', '面对面', '文字翻译', '拍照翻译', '资源包', '翻译记录']) {
      expect(find.text(label), findsOneWidget, reason: '$label 不在宫格里');
    }
  });

  testWidgets('palette 能切到 VUB / 追豆，并且真的写进了 SDK 配置', (tester) async {
    useSkin(demoSkins.first);
    addTearDown(() => useSkin(demoSkins.first)); // 全局 notifier 不还原会串到别的用例

    await tester.pumpWidget(const DemoApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.palette_outlined));
    await tester.pumpAndSettle();

    // 几套都在，且当前选中的是默认
    expect(find.text('SDK 默认'), findsOneWidget);
    expect(find.text('VUB AI'), findsOneWidget);
    expect(find.text('追豆 padu'), findsOneWidget);
    expect(find.text('awei ai'), findsOneWidget);
    expect(find.text('拍问'), findsOneWidget);

    await tester.tap(find.text('VUB AI'));
    await tester.pumpAndSettle();

    expect(currentSkin.value.name, 'VUB AI');
    expect(find.text('当前外观：VUB AI'), findsOneWidget);
    // SDK 侧确实换了：主色与纯黑底都要落到全局配置里，
    // 只改宿主壳不改 SDK，是「换了皮但页面还是绿的」那种假切换。
    final cfg = KunjingAiTheme.config.value;
    expect(cfg.brand.accent, const Color(0xFF0A84FF));
    expect(cfg.palette?.bg, const Color(0xFF000000));
    expect(cfg.palette?.pillLine, isNull, reason: '其它皮肤不配 pillLine');
    expect(cfg.dialogStyle, KunjingAiDialogStyle.classic, reason: '其它皮肤保持经典弹窗');
    expect(cfg.chrome.topNav, KunjingAiTopNav.minimal);
  });

  testWidgets('palette 能切到 awei ai（灰底黄按钮浅色主题）', (tester) async {
    useSkin(demoSkins.first);
    addTearDown(() => useSkin(demoSkins.first));

    await tester.pumpWidget(const DemoApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.palette_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('awei ai'));
    await tester.pumpAndSettle();

    expect(currentSkin.value.name, 'awei ai');
    expect(currentSkin.value.dark, isFalse, reason: 'awei 是浅色主题');
    expect(find.text('当前外观：awei ai'), findsOneWidget);
    final cfg = KunjingAiTheme.config.value;
    expect(cfg.brand.accent, const Color(0xFFFFF100), reason: '按钮/主色是明黄');
    expect(cfg.brand.brightness, Brightness.light);
    expect(cfg.palette?.bg, const Color(0xFFF4F5F7), reason: '页面底是浅灰');
    expect(cfg.palette?.card, const Color(0xFFFFFFFF), reason: '输入框/卡片白');
    expect(cfg.palette?.fill, const Color(0xFFEDEDE3), reason: '胶囊/输入框/译文区填充底 #EDEDE3');
    expect(cfg.palette?.primaryBg, const Color(0xFF111111), reason: '弹窗普通主按钮也统一黑底');
    expect(cfg.palette?.primaryFg, const Color(0xFFFFF100), reason: '弹窗普通主按钮也统一黄字');
    expect(cfg.palette?.t1, const Color(0xFF1A1A1A), reason: '主文字近黑');
    expect(cfg.hairlineBorder, isFalse, reason: 'awei 关闭全站常规 1px 描边');
    expect(cfg.chrome.topNav, KunjingAiTopNav.minimal, reason: 'awei 顶栏用 minimal 让头部统一页面背景色（不新增参数）');
    // 页面底不能只靠 colorSchemeSeed：M3 会按黄种子把 surface 染成奶油黄 #FDF9ED，
    // 必须显式把 palette.bg 写进宿主 Theme 的 scaffoldBackgroundColor。
    final appTheme = Theme.of(tester.element(find.byType(Scaffold).first));
    expect(appTheme.scaffoldBackgroundColor, const Color(0xFFF4F5F7),
        reason: '页面底必须是浅灰 #F4F5F7，不能被黄种子染成暖黄');
  });

  testWidgets('palette 能切到拍问（墨绿近黑底 + 薄荷绿主色）', (tester) async {
    useSkin(demoSkins.first);
    addTearDown(() => useSkin(demoSkins.first));

    await tester.pumpWidget(const DemoApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.palette_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('拍问'));
    await tester.pumpAndSettle();

    expect(currentSkin.value.name, '拍问');
    expect(currentSkin.value.dark, isTrue, reason: '拍问是深色主题');
    expect(find.text('当前外观：拍问'), findsOneWidget);
    final cfg = KunjingAiTheme.config.value;
    expect(cfg.brand.accent, const Color(0xFF66D4AF), reason: '主色是薄荷绿');
    expect(cfg.brand.brightness, Brightness.dark);
    expect(cfg.palette?.bg, const Color(0xFF080A0A), reason: '页面底近黑（兜底色）');
    expect(cfg.palette?.bgGradient, const [
      Color(0xFF114638),
      Color(0xFF0D2D24),
      Color(0xFF09100E),
      Color(0xFF080A0A),
    ], reason: '页面背景是顶部暗绿迅速收成近黑');
    expect(cfg.palette?.bgGradientStops, const [0.0, 0.06, 0.15, 0.22],
        reason: '绿只占顶部 15% 左右');
    expect(cfg.palette?.card, const Color(0xFF1C2023), reason: '卡片/麦克风胶囊深灰');
    expect(cfg.palette?.fill, const Color(0xFF17302A), reason: '语种胶囊填充墨绿');
    expect(cfg.palette?.line, const Color(0x00000000), reason: '描边与分隔线全透明');
    expect(cfg.palette?.pillLine, const Color(0xFF66D4AF), reason: '仅语种胶囊保留薄荷绿描边');
    expect(cfg.palette?.primaryFg, const Color(0xFFFFFFFF), reason: '主色底文字用白色');
    expect(cfg.chrome.topNav, KunjingAiTopNav.minimal, reason: '透明顶栏 + 细箭头');
    expect(cfg.dialogAnimation, isTrue, reason: '仅拍问开启弹窗进出场动画');
    expect(cfg.dialogStyle, KunjingAiDialogStyle.minimal, reason: '仅拍问用极简弹窗样式');
  });
}

