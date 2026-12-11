import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';

/// 记录详情页的删除：二次确认、删完回列表、拍照记录连图一起删。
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

  testWidgets('详情页删除：取消不删、确认后回列表且记录消失', (tester) async {
    final state = AppState()..prepareReady();
    state.addHistory(entry('del-1'));
    await pumpApp(tester, state);
    await pushNamed(tester, AppRoutes.history);

    await tester.tap(find.text('文字翻译 · 中文→English').first);
    await tester.pumpAndSettle();
    expect(find.text('记录详情'), findsOneWidget);
    expect(trashIcon, findsOneWidget, reason: '详情页右上角要有删除入口');

    // 取消：什么都不该变。
    await tester.tap(trashIcon);
    await tester.pumpAndSettle();
    expect(find.text('删除这条记录？'), findsOneWidget);
    // 18 号文档：弹窗副标题全量移除 —— 这句「删除后无法恢复。」不该再出现。
    expect(find.text('删除后无法恢复。'), findsNothing, reason: '副标题已按产品要求删除');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('记录详情'), findsOneWidget, reason: '取消后应留在详情页');
    expect(state.history.length, 1);

    // 确认：回列表、条目消失。
    await tester.tap(trashIcon);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('记录详情'), findsNothing, reason: '删完不能停在详情页');
    expect(state.history, isEmpty);
    expect(state.selectedHistory, isNull);
    expect(find.text('文字翻译 · 中文→English'), findsNothing);
    expect(find.text('暂无翻译记录，完成翻译后会保存在这里'), findsOneWidget);
  });
}
