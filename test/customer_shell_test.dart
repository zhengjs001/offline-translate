import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_nav.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';

/// B0 客户壳回归。
///
/// 客户的结构是「他们自己的首页 → 一个离线翻译入口 → 他们的六宫格 → 我们 7 屏」。
/// 也就是说 **SDK 页面永远是宿主 push 上来的**，`MaterialPageRoute(builder:)`
/// 造出来的路由 `settings.name` 是 null —— 原来「当前在哪一页」靠它判断，
/// 判成 `/s-home`，于是：
///   * 未保存确认永不出现（用户手一滑译文就没了）；
///   * 返回箭头 `replace` 到 `/s-home`，客户没配那个路由 → 直接抛
///     「Could not find a generator for route」。
///
/// 这两条都在这里钉住。
void main() {
  /// 客户壳：一个按钮 push 我们的页面，**不带 settings.name**。
  Future<AppState> pumpCustomerShell(
    WidgetTester tester, {
    bool pushPage = true,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState();
    KunjingAiRuntime.state = state;
    addTearDown(() {
      KunjingAiRuntime.reset();
      state.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: KunjingAiTranslateKit.supportedLocales,
      localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
      // 注意：客户壳里**没有** `/s-home` 这条命名路由 —— 这正是回归的前提。
      home: KunjingAiTranslateKit.wrap(
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: pushPage
                    ? () => Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => const KunjingAiTextPage()),
                        )
                    : null,
                child: const Text('离线翻译'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    return state;
  }

  final backButton =
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back');

  testWidgets('客户 push 进来的页（settings.name 为 null）也会弹保存确认', (tester) async {
    final state = await pumpCustomerShell(tester);
    await tester.tap(find.text('离线翻译'));
    await tester.pumpAndSettle();
    expect(find.text('文字翻译'), findsWidgets, reason: '应进入文字翻译页');

    // 页面上有内容 = 有未保存内容。
    await tester.enterText(find.byType(TextField), '你好，很高兴认识你');
    await tester.pump();

    await tester.tap(backButton);
    await tester.pumpAndSettle();
    expect(find.text('保存本次翻译？'), findsOneWidget,
        reason: '客户 push 的路由没有 settings.name，判据要落在页面自登记上');

    // 选「保存」：写进历史并回到客户的页面。
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('离线翻译'), findsOneWidget, reason: '应回到客户的首页');
    expect(state.history, isNotEmpty, reason: '保存后历史里要有这一条');

    // 「已保存」toast 自带 1.8s 定时器，不跑完收尾会报「A Timer is still pending」。
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('返回是出栈，不是 replace 到 /s-home（客户壳里那路由不存在）', (tester) async {
    await pumpCustomerShell(tester);
    await tester.tap(find.text('离线翻译'));
    await tester.pumpAndSettle();

    // 从文字页进历史：这条路径原来点返回会跳首页，把用户丢出翻译流程。
    // 不能 await：`Navigator.push` 的 Future 要等这个页面被 pop 才完成。
    unawaited(AppNav.go(tester.element(find.byType(TextField)), AppRoutes.history));
    await tester.pumpAndSettle();
    expect(find.text('历史记录'), findsWidgets, reason: '应进入历史页');

    await tester.tap(backButton);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget,
        reason: '从历史返回应回文字翻译页，而不是 `/s-home`');
    expect(tester.takeException(), isNull,
        reason: '客户壳没配 /s-home，写死 replace 过去会抛「找不到路由」');
  });

  testWidgets('KunjingAiRouter.close() 静默保存并清掉自登记状态', (tester) async {
    final state = await pumpCustomerShell(tester);
    await tester.tap(find.text('离线翻译'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '测试一下退出前保存');
    await tester.pump();

    expect(AppNav.activeRoute, AppRoutes.text);

    // 客户的「退出离线翻译」按钮：不动导航栈，只收尾。
    await KunjingAiRouter.close();
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget, reason: 'close 不该改宿主的导航栈');
    expect(state.history, isNotEmpty, reason: '未保存的内容要静默落盘，不能随退出丢掉');
  });

  testWidgets('清空历史 / 清空资源是两个独立动作', (tester) async {
    final state = await pumpCustomerShell(tester, pushPage: false);

    state.addHistory(const HistoryEntry(
      type: '文字翻译',
      summary: '文字翻译 · 中文→English',
      meta: '1 句 · 12:00',
      src: '你好',
      mt: 'Hello',
      key: 'k1',
    ));
    expect(state.history, hasLength(1));

    await KunjingAiRouter.clearHistory();
    expect(state.history, isEmpty, reason: '清历史不该顺手删模型');
    // 资源没动：清历史不能触发下载任务状态变化。
    expect(state.hasActiveDownload, isFalse);
  });
}
