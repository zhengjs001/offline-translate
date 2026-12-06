import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sdk_demo/main.dart';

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

    for (final label in ['同声听译', '面对面', '文字翻译', '拍照翻译', '资源包', '历史记录']) {
      expect(find.text(label), findsOneWidget, reason: '$label 不在宫格里');
    }
  });
}
