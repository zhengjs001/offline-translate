import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_service.dart';
import 'package:kunjingai_offline_translate/src/features/history/history_detail_page.dart';
import 'package:kunjingai_offline_translate/src/features/history/history_page.dart';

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

  /// 详情页语言胶囊的方向：源语在左、目标语在右。
  ///
  /// 真实故障：4027 及更早的拍照/文字记录保存时**没写** `srcLang/tgtLang`，
  /// 落到 `HistoryEntry` 的默认 zh→en。用户拍的是 English→中文，列表读 summary
  /// 显示正确，点进详情却变成「中文→English」。修了两处：写入侧补字段（新记录），
  /// 展示侧从 summary 反解兜底（旧记录）。
  group('详情页语言对方向', () {
    Future<void> openDetail(WidgetTester tester, HistoryEntry e) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = AppState()..prepareReady();
      state.addHistory(e);
      await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
      await tester.pump();
      await tester.tap(find.text('历史记录').first);
      await tester.pumpAndSettle();
      // 点第一行（整行可点，点标题即可）
      await tester.tap(find.text(e.summary).first);
      await tester.pumpAndSettle();
      expect(find.byType(HistoryDetailPage), findsOneWidget);
    }

    testWidgets('English→中文 的记录，详情不能显示成 中文→English', (tester) async {
      await openDetail(
        tester,
        HistoryEntry(
          type: '拍照翻译',
          summary: '拍照翻译 · English→中文',
          meta: '0 句 · 18:31',
          src: 'For Rent',
          mt: '出租',
          key: 'legacy-camera',
          // 故意不传 srcLang/tgtLang：模拟旧存档落到默认 zh→en 的状态
        ),
      );

      final en = tester.getTopLeft(find.descendant(
        of: find.byType(HistoryDetailPage),
        matching: find.text('English'),
      ));
      final zh = tester.getTopLeft(find.descendant(
        of: find.byType(HistoryDetailPage),
        matching: find.text('中文'),
      ));
      expect(en.dx, lessThan(zh.dx), reason: 'English 是源语，必须在左边');
    });

    testWidgets('新记录按存下来的字段显示（中→英）', (tester) async {
      await openDetail(
        tester,
        HistoryEntry(
          type: '文字翻译',
          summary: '文字翻译 · 中文→English',
          meta: '1 句 · 18:32',
          src: '你好',
          mt: 'Hello',
          key: 'new-text',
          srcLang: 'zh',
          tgtLang: 'en',
        ),
      );

      final zh = tester.getTopLeft(find.descendant(
        of: find.byType(HistoryDetailPage),
        matching: find.text('中文'),
      ));
      final en = tester.getTopLeft(find.descendant(
        of: find.byType(HistoryDetailPage),
        matching: find.text('English'),
      ));
      expect(zh.dx, lessThan(en.dx), reason: '中文是源语，必须在左边');
    });
  });

  /// 面对面记录详情：点播报后「合成中」必须转圈。
  ///
  /// 真实故障：这一支只监听了 `TtsService.speaking`（**出声之后**），而合成
  /// （几百毫秒到数秒）期间状态挂在 `preparing` 上 —— 按钮毫无变化，用户判定
  /// 「没点到 / 语音坏了」。同声听译气泡、文字页、文字记录的双卡都是两态合并
  /// 监听的，只有面对面这一支漏了，观感差异就是「点它不转圈」。
  ///
  /// 这里不真去合成（测试环境没有原生 TTS），直接把 `preparing` 置上再 pump，
  /// 验证的是**绑定关系**：状态变了按钮必须变。
  testWidgets('面对面详情：合成期间按钮转圈', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const srcText = '我们回家，然后等一下去吃饭了。做嘛？';
    const mtText = 'Let us go home, then wait for a meal. What?';
    const line = HistoryLine(src: srcText, mt: mtText, mtLang: 'en');
    final state = AppState()..prepareReady();
    state.addHistory(const HistoryEntry(
      type: '面对面',
      summary: '面对面 · 中文⇄English',
      meta: '2 句 · 16:40',
      src: srcText,
      mt: mtText,
      key: 'face-a',
      lines: [line],
      srcLang: 'zh',
      tgtLang: 'en',
    ));

    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('面对面 · 中文⇄English').first);
    await tester.pumpAndSettle();

    expect(find.byType(HistoryDetailPage), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: '空闲不该有转圈');

    // 模拟「点了，正在合成」。
    TtsService.instance.preparing.value = const TtsUtterance(mtText, null);
    addTearDown(() => TtsService.instance.preparing.value = null);
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget,
        reason: '合成期不转圈 → 用户认为没点到');
  });
}
