import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/core/app_state.dart';
import 'package:offline_translate/features/history/history_page.dart';

/// 历史列表整行可点（TC-HI-05）。
///
/// 曾经的真实故障：`GestureDetector` 用默认的 `deferToChild`，只有「子节点真正
/// 占据的矩形」才参与命中 —— 行内上下各 15px 内边距、标题与副标题之间 3px 间隙、
/// 以及标题右侧到箭头之间的大片留白全都不响应。用户在留白处点，界面毫无动静，
/// 表现就是「这一条有时候点不进去、有时候又能点」。
void main() {
  HistoryEntry entry(String type, String summary, String meta, String key) =>
      HistoryEntry(type: type, summary: summary, meta: meta, src: '你好', mt: 'Hello', key: key);

  Future<AppState> pumpHistory(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()..prepareReady();
    // 第一条刻意做「短标题」：右侧留白最宽，正是用户截图里点不进去的那种。
    state.addHistory(entry('文字翻译', '文字翻译 · zh→en', '1 句 · 13:06', 'text-a'));
    state.addHistory(entry('拍照翻译', '拍照翻译 · 中文→English', '0 句 · 12:50', 'camera-b'));

    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
    // 从首页进历史列表
    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    return state;
  }

  /// 第一行的可点矩形（整行，含内边距）。
  Rect firstRowRect(WidgetTester tester) => tester.getRect(
        find
            .ancestor(
              of: find.text('文字翻译 · zh→en'),
              matching: find.byType(GestureDetector),
            )
            .first,
      );

  testWidgets('点行内上内边距（空白处）也能进详情', (tester) async {
    await pumpHistory(tester);
    final r = firstRowRect(tester);
    expect(r.height, greaterThan(48), reason: '整行高度应满足最小触摸目标');

    // 顶部 4px：纯内边距，旧实现里这块完全不响应
    await tester.tapAt(Offset(r.center.dx, r.top + 4));
    await tester.pumpAndSettle();
    expect(find.text('记录详情'), findsOneWidget, reason: '点上内边距应进得去');
  });

  testWidgets('点标题右侧留白也能进详情', (tester) async {
    await pumpHistory(tester);
    final r = firstRowRect(tester);
    final titleRect = tester.getRect(find.text('文字翻译 · zh→en'));

    // 标题右边缘与箭头左边缘之间的空白：故意取中点，两边都留出余量
    final gapCenter = (titleRect.right + (r.right - 22)) / 2;
    await tester.tapAt(Offset(gapCenter, r.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('记录详情'), findsOneWidget, reason: '标题右侧留白应可点');
  });

  testWidgets('点中的是哪一条就进哪一条', (tester) async {
    final state = await pumpHistory(tester);
    final r = tester.getRect(
      find
          .ancestor(
            of: find.text('拍照翻译 · 中文→English'),
            matching: find.byType(GestureDetector),
          )
          .first,
    );

    await tester.tapAt(Offset(r.center.dx, r.bottom - 4));
    await tester.pumpAndSettle();

    expect(find.text('记录详情'), findsOneWidget);
    expect(state.selectedHistory?.key, 'camera-b', reason: '索引错位会选到隔壁那条');
  });

  testWidgets('列表为空时不渲染任何行', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(OfflineTranslateApp(
      skipConsent: true,
      state: AppState()..prepareReady(),
    ));
    await tester.pump();
    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();

    expect(find.byType(HistoryPage), findsOneWidget);
    expect(find.text('暂无翻译记录，完成翻译后会保存在这里'), findsOneWidget);
  });
}
