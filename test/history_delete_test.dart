import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/history/history_page.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';

/// 翻译记录删除：左滑单删、长按多选批量删、详情页不再提供删除。
void main() {
  HistoryEntry entry(String key, {String? imagePath, String? renderedPath}) {
    return HistoryEntry(
      type: '文字翻译',
      summary: '文字翻译 · 中文→English',
      meta: '1 句 · 09:05',
      src: '你好，很高兴认识你。',
      mt: 'Hello, nice to meet you.',
      key: key,
      imagePath: imagePath,
      renderedPath: renderedPath,
    );
  }

  Future<void> pumpApp(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
  }

  Future<void> pushNamed(WidgetTester tester, String route) async {
    final el = tester.element(find.byType(Navigator)) as StatefulElement;
    (el.state as NavigatorState).pushNamed(route);
    await tester.pumpAndSettle();
  }

  final trashIcon = find.byWidgetPredicate(
    (w) => w is ProtoIconWidget && w.name == 'trash',
  );
  final swipeDelete = find.byKey(const Key('hist-swipe-delete'));
  final deleteBar = find.byKey(const Key('hist-delete-bar'));

  test('removeHistory：条目移除、选中态清空、重复删不抛', () {
    final state = AppState();
    addTearDown(state.dispose);
    state.addHistory(entry('a'));
    state.addHistory(entry('b'));
    state.selectHistory(state.history.firstWhere((e) => e.key == 'a'));

    final removed = state.removeHistory('a');

    expect(removed?.key, 'a');
    expect(state.history.map((e) => e.key), ['b']);
    expect(state.selectedHistory, isNull, reason: '删的就是选中那条，选中态必须清空');
    expect(state.removeHistory('a'), isNull, reason: '幂等：再删一次返回 null 而不是抛');
  });

  test('removeHistory：拍照记录连同两张图一起删', () async {
    final dir = await Directory.systemTemp.createTemp('yileme_hist_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final before = File('${dir.path}/shot_20260101_120000.jpg')
      ..writeAsBytesSync(List<int>.filled(64, 1));
    final after = File('${dir.path}/shot_20260101_120000_translated.png')
      ..writeAsBytesSync(List<int>.filled(64, 2));

    final state = AppState();
    addTearDown(state.dispose);
    state.addHistory(entry('cam', imagePath: before.path, renderedPath: after.path));
    state.removeHistory('cam');

    // 删文件是 unawaited 的：给 IO 一点时间，最多等 500ms。
    for (var i = 0; i < 50; i++) {
      if (!before.existsSync() && !after.existsSync()) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(before.existsSync(), isFalse, reason: '原图应被删掉，否则删了记录还占着空间');
    expect(after.existsSync(), isFalse, reason: '译文图同样要删');
  });

  testWidgets('详情页不再提供删除入口', (tester) async {
    final state = AppState()..prepareReady();
    state.addHistory(entry('detail-1'));
    await pumpApp(tester, state);
    await pushNamed(tester, AppRoutes.history);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.text('记录详情'), findsOneWidget);
    expect(trashIcon, findsNothing, reason: '删除只在历史列表（左滑 / 长按多选），详情页不该有垃圾桶');
  });

  group('左滑删除', () {
    testWidgets('左滑露出删除按钮 → 确认弹窗 → 取消保留、确认删除', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('swipe-a'));
      state.addHistory(entry('swipe-b'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);

      // 初始不显示删除按钮。
      expect(swipeDelete, findsNothing);

      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(swipeDelete, findsOneWidget, reason: '左滑后应露出删除按钮');

      // 点删除 → 确认弹窗：与返回弹窗同一套 ProtoDialog —— 无顶部图标、
      // 右上角 X 关闭、标题 + 取消/删除两个按钮。
      await tester.tap(swipeDelete);
      await tester.pumpAndSettle();
      expect(find.text('确定要删除这条数据吗？'), findsOneWidget);
      final closeX = find.byKey(const Key('proto-dialog-close'));
      expect(closeX, findsOneWidget, reason: '所有弹窗右上角都要有 X');
      expect(
        find.descendant(
          of: find.byType(ProtoDialog),
          matching: find.byWidgetPredicate(
            (w) => w is ProtoIconWidget && w.name == 'trash',
          ),
        ),
        findsNothing,
        reason: '弹窗顶部图标已按产品要求去掉',
      );

      // 点 X：等同取消，记录保留、卡片收起。
      await tester.tap(closeX);
      await tester.pumpAndSettle();
      expect(find.text('确定要删除这条数据吗？'), findsNothing);
      expect(state.history.length, 2);
      expect(swipeDelete, findsNothing, reason: '关闭后卡片应收起');

      // 再滑一次：点「取消」同样保留。
      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      await tester.tap(swipeDelete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('确定要删除这条数据吗？'), findsNothing);
      expect(state.history.length, 2);

      // 再滑一次并确认删除。
      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      await tester.tap(swipeDelete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      // addHistory 头插：列表第一条是后加的 swipe-b，删掉的就是它。
      expect(state.history.map((e) => e.key), ['swipe-a']);
      expect(find.text('文字翻译'), findsOneWidget);
    });

    testWidgets('展开后点卡片只收回、不跳详情', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('close-a'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);

      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(swipeDelete, findsOneWidget);

      await tester.tap(find.text('文字翻译').first);
      await tester.pumpAndSettle();
      expect(find.text('记录详情'), findsNothing, reason: '展开状态点卡片应先收回');
      expect(swipeDelete, findsNothing);
      expect(find.text('翻译记录'), findsWidgets);
    });

    testWidgets('删除胶囊展开时右滑只收卡片、不返回上一页', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('right-a'));
      state.addHistory(entry('right-b'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);
      expect(find.byType(HistoryPage), findsOneWidget);

      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(swipeDelete, findsOneWidget, reason: '左滑后应露出删除按钮');

      // 从左往右滑：本意是把卡片推回、收起删除胶囊，不能被外层右滑返回抢走。
      await tester.drag(find.text('文字翻译').first, const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(find.byType(HistoryPage), findsOneWidget, reason: '页面应仍在翻译记录，而不是返回上一页');
      expect(find.text('记录详情'), findsNothing);
      expect(swipeDelete, findsNothing, reason: '右滑应把卡片推回原位、收起删除胶囊');
    });
  });

  group('长按多选删除', () {
    testWidgets('长按进入多选、全选切换、完成退出', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('multi-a'));
      state.addHistory(entry('multi-b'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);

      await tester.longPress(find.text('文字翻译').first);
      await tester.pumpAndSettle();

      expect(find.text('全选'), findsOneWidget);
      expect(find.text('已选择1项'), findsOneWidget, reason: '长按的那条自动选中');
      expect(find.text('完成'), findsOneWidget);
      expect(deleteBar, findsOneWidget);

      // 多选模式下点卡片 = 切换勾选。
      await tester.tap(find.text('文字翻译').last);
      await tester.pumpAndSettle();
      expect(find.text('已选择2项'), findsOneWidget);

      // 全选 → 取消全选。
      expect(find.text('全选'), findsNothing, reason: '已全选时按钮文案变为取消全选');
      await tester.tap(find.text('取消全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选择0项'), findsOneWidget);
      expect(find.text('全选'), findsOneWidget);

      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选择2项'), findsOneWidget);

      // 完成：退出多选、不删除。
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(find.text('完成'), findsNothing);
      expect(find.text('翻译记录'), findsWidgets);
      expect(state.history.length, 2);
    });

    testWidgets('多选删除：未选时按钮禁用，确认后批量删除并退出多选', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('del-a'));
      state.addHistory(entry('del-b'));
      state.addHistory(entry('del-c'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);

      await tester.longPress(find.text('文字翻译').first);
      await tester.pumpAndSettle();
      expect(find.text('已选择1项'), findsOneWidget);

      // 取消勾选到 0 项：删除栏点了不弹窗。
      await tester.tap(find.text('文字翻译').first);
      await tester.pumpAndSettle();
      expect(find.text('已选择0项'), findsOneWidget);
      await tester.tap(deleteBar);
      await tester.pumpAndSettle();
      expect(find.text('确定要删除这条数据吗？'), findsNothing,
          reason: '没选中任何项时删除按钮应禁用');

      // 全选后删除。
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选择3项'), findsOneWidget);
      await tester.tap(deleteBar);
      await tester.pumpAndSettle();
      expect(find.text('确定要删除这条数据吗？'), findsOneWidget);
      await tester.tap(find.text('删除').last);
      await tester.pumpAndSettle();

      expect(state.history, isEmpty);
      expect(find.text('暂无翻译记录'), findsOneWidget);
      expect(find.text('全选'), findsNothing, reason: '删完自动退出多选');
      expect(find.text('翻译记录'), findsWidgets);
    });

    testWidgets('多选模式下左滑禁用、系统返回先退出多选', (tester) async {
      final state = AppState()..prepareReady();
      state.addHistory(entry('lock-a'));
      state.addHistory(entry('lock-b'));
      await pumpApp(tester, state);
      await pushNamed(tester, AppRoutes.history);

      await tester.longPress(find.text('文字翻译').first);
      await tester.pumpAndSettle();

      // 左滑不生效。
      await tester.drag(find.text('文字翻译').first, const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(swipeDelete, findsNothing, reason: '多选模式下应禁用左滑');

      // 系统返回：先退出多选，仍留在历史列表。
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('全选'), findsNothing);
      expect(find.text('翻译记录'), findsWidgets);
      expect(state.history.length, 2);
    });
  });
}
