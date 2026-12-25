import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_config.dart';
import 'package:kunjingai_offline_translate/src/api/kunjingai_theme.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_scaffold.dart';

/// 右滑返回：SDK 所有页面统一经 ProtoBackground 挂 ProtoBackSwipe。
///
/// 重点验收：
///   * 右滑超过阈值 → 走 maybePop（保留 SlidePageRoute 反向转场）；
///   * 左滑 / 竖向滚动 / 短距离右滑不误触；
///   * PopScope(canPop: false) 的离开前收尾（停麦、保存确认）不被绕过；
///   * 根页面右滑不崩、不乱跳。
void main() {
  tearDown(() => KunjingAiTheme.apply(const KunjingAiConfig()));

  Widget wrap(Widget home) => MaterialApp(
        home: home,
      );

  Future<void> openSecondPage(WidgetTester tester, {Widget? second}) async {
    await tester.pumpWidget(wrap(Builder(
      builder: (context) => TextButton(
        onPressed: () => Navigator.of(context).push(
          SlidePageRoute<void>(
            page: second ??
                ProtoBackground(
                  child: Scaffold(
                    body: Center(child: Text('二级页', textDirection: TextDirection.ltr)),
                  ),
                ),
            settings: const RouteSettings(name: '/s-resources'),
          ),
        ),
        child: const Text('首页'),
      ),
    )));
    await tester.tap(find.text('首页'));
    await tester.pumpAndSettle();
    expect(find.text('二级页'), findsOneWidget);
  }

  Future<void> swipe(WidgetTester tester, Offset from, Offset to) async {
    final gesture = await tester.startGesture(from);
    // 分多步移动，模拟真实拖拽（Listener 逐帧收 PointerMoveEvent）。
    for (var i = 1; i <= 8; i++) {
      await gesture.moveTo(Offset.lerp(from, to, i / 8)!);
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  testWidgets('右滑超过阈值触发返回', (tester) async {
    await openSecondPage(tester);
    await swipe(tester, const Offset(20, 300), const Offset(180, 300));
    expect(find.text('二级页'), findsNothing);
    expect(find.text('首页'), findsOneWidget);
  });

  testWidgets('左滑不触发返回（留给历史左滑删除等子手势）', (tester) async {
    await openSecondPage(tester);
    await swipe(tester, const Offset(200, 300), const Offset(40, 300));
    expect(find.text('二级页'), findsOneWidget);
  });

  testWidgets('竖向滑动不触发返回', (tester) async {
    await openSecondPage(tester);
    await swipe(tester, const Offset(80, 120), const Offset(80, 340));
    expect(find.text('二级页'), findsOneWidget);
  });

  testWidgets('短距离右滑不触发返回', (tester) async {
    await openSecondPage(tester);
    await swipe(tester, const Offset(20, 300), const Offset(60, 300));
    expect(find.text('二级页'), findsOneWidget);
  });

  testWidgets('右滑走 maybePop，不绕过 PopScope 的离开前收尾', (tester) async {
    var invoked = 0;
    await openSecondPage(
      tester,
      second: PopScope<void>(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) => invoked++,
        child: ProtoBackground(
          child: Scaffold(
            body: Center(child: Text('二级页', textDirection: TextDirection.ltr)),
          ),
        ),
      ),
    );
    await swipe(tester, const Offset(20, 300), const Offset(180, 300));
    expect(invoked, 1, reason: '应走 PopScope 收尾，不能绕过');
    expect(find.text('二级页'), findsOneWidget, reason: 'canPop:false 时页面应仍在');
  });

  testWidgets('根页面右滑不报错也不离开', (tester) async {
    await tester.pumpWidget(wrap(ProtoBackground(
      child: Scaffold(
        body: Center(child: Text('首页', textDirection: TextDirection.ltr)),
      ),
    )));
    await tester.pumpAndSettle();
    await swipe(tester, const Offset(20, 300), const Offset(180, 300));
    expect(find.text('首页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Widget guarded(ValueListenable<bool> suppress) => ProtoBackground(
        suppressBackSwipe: suppress,
        child: Scaffold(
          body: Center(child: Text('二级页', textDirection: TextDirection.ltr)),
        ),
      );

  testWidgets('suppressBackSwipe=true 时右滑不返回，解除后恢复', (tester) async {
    final suppress = ValueNotifier<bool>(true);
    addTearDown(suppress.dispose);
    await openSecondPage(tester, second: guarded(suppress));

    await swipe(tester, const Offset(20, 300), const Offset(180, 300));
    expect(find.text('二级页'), findsOneWidget, reason: '抑制期间右滑不该返回上一页');

    suppress.value = false;
    await tester.pump();
    await swipe(tester, const Offset(20, 300), const Offset(180, 300));
    expect(find.text('二级页'), findsNothing, reason: '解除抑制后右滑应恢复正常返回');
  });

  testWidgets('按下后才进入抑制态：拖动中同样放弃返回', (tester) async {
    final suppress = ValueNotifier<bool>(false);
    addTearDown(suppress.dispose);
    await openSecondPage(tester, second: guarded(suppress));

    final gesture = await tester.startGesture(const Offset(20, 300));
    await gesture.moveTo(const Offset(60, 300));
    await tester.pump();
    // 模拟：按下之后卡片才左滑展开，删除胶囊出现。
    suppress.value = true;
    await tester.pump();
    await gesture.moveTo(const Offset(200, 300));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('二级页'), findsOneWidget, reason: '_onMove 也要复查抑制开关，不能只在 _onDown 查');
  });
}
