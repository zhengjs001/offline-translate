import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/features/listen/listen_record_bar.dart';

/// 底部控制条：**按钮位置必须与状态无关**。
///
/// 用户明确提过「现在是一高一低」—— 待机时没有计时行，录音中凭空多出
/// 22+14px，按钮被顶上去，刚按过的位置下一次就点空。这个测试就是钉死这一条：
/// 三个状态下按钮矩形必须完全重合。
Future<Rect> _pumpBar(
  WidgetTester tester,
  String state, {
  int seconds = 0,
  int queued = 0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: 360,
            child: ListenRecordBar(
              state: state,
              seconds: seconds,
              queued: queued,
              idleLabelKey: 'listen.start',
              onTap: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return tester.getRect(find.byKey(ListenRecordBar.micKey));
}

void main() {
  testWidgets('待机 / 录音中 / 已暂停：按钮矩形完全重合', (tester) async {
    final idle = await _pumpBar(tester, 'idle');
    final recording = await _pumpBar(tester, 'recording', seconds: 45);
    final paused = await _pumpBar(tester, 'paused', seconds: 45);

    expect(recording, idle, reason: '录音中比待机多了计时行，按钮不能因此位移');
    expect(paused, idle, reason: '暂停态与待机也不能有位移');
    expect(recording.top, paused.top);
  });

  testWidgets('识别队列有积压时按钮也不动', (tester) async {
    final empty = await _pumpBar(tester, 'recording');
    final busy = await _pumpBar(tester, 'recording', queued: 3);
    expect(busy, empty, reason: '换提示文案不该改变布局高度');
  });

  testWidgets('控制条总高等于常量之和', (tester) async {
    await _pumpBar(tester, 'recording', seconds: 12);
    final bar = tester.getRect(find.byType(ListenRecordBar));
    expect(bar.height, closeTo(ListenRecordBar.totalHeight, 0.5));
  });

  testWidgets('三个状态都在同一处渲染按钮，且可点', (tester) async {
    var taps = 0;
    for (final state in ['idle', 'recording', 'paused']) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 360,
                child: ListenRecordBar(
                  state: state,
                  seconds: 0,
                  idleLabelKey: 'listen.start',
                  onTap: () => taps++,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(ListenRecordBar.micKey));
      await tester.pump();
      expect(taps, greaterThan(0), reason: '$state 状态下按钮点不动');
      taps = 0;
    }
  });

  testWidgets('保存中按钮置灰且不可点', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              child: ListenRecordBar(
                state: 'paused',
                seconds: 10,
                idleLabelKey: 'listen.start',
                saving: true,
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(ListenRecordBar.micKey));
    await tester.pump();
    expect(taps, 0, reason: '排空识别队列期间再点会清掉待识别的句子');
  });

  /// 加载环：画在按钮外面，所以最容易坏的就是「把按钮撑大」这件事。
  group('模型加载中的扫描环', () {
    Future<Rect> pumpBar(
      WidgetTester tester, {
      bool loading = false,
      bool saving = false,
      bool reduceMotion = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduceMotion),
            child: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: 360,
                  child: ListenRecordBar(
                    state: 'idle',
                    seconds: 0,
                    idleLabelKey: loading ? 'listen.asrLoading' : 'listen.start',
                    loading: loading,
                    saving: saving,
                    onTap: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return tester.getRect(find.byKey(ListenRecordBar.micKey));
    }

    testWidgets('只有加载态才画环', (tester) async {
      await pumpBar(tester);
      expect(find.byKey(ListenRecordBar.ringKey), findsNothing);

      await pumpBar(tester, loading: true);
      expect(find.byKey(ListenRecordBar.ringKey), findsOneWidget);
    });

    testWidgets('加载中按钮矩形与待机完全一致', (tester) async {
      final idle = await pumpBar(tester);
      final loading = await pumpBar(tester, loading: true);
      expect(loading, idle, reason: '环比按钮大 12px，一旦撑大槽位按钮就上移了');
      // 再确认控制条总高没被环带跑。
      expect(
        tester.getRect(find.byType(ListenRecordBar)).height,
        closeTo(ListenRecordBar.totalHeight, 0.5),
      );
    });

    testWidgets('加载中仍然可点（点了弹提示，不是死按钮）', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 360,
              child: ListenRecordBar(
                state: 'idle',
                seconds: 0,
                idleLabelKey: 'listen.asrLoading',
                loading: true,
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(ListenRecordBar.micKey));
      await tester.pump();
      expect(taps, 1);
      // 动画在跑，不能 pumpAndSettle（会超时），收尾停掉。
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('saving 压过 loading：灰按钮不画环', (tester) async {
      await pumpBar(tester, loading: true, saving: true);
      expect(find.byKey(ListenRecordBar.ringKey), findsNothing);
    });

    testWidgets('加载结束后动画必须停 —— 否则 pumpAndSettle 永远等不到', (tester) async {
      await pumpBar(tester, loading: true);
      await tester.pump(const Duration(milliseconds: 400));
      // 变回就绪：控制器要 stop 并归零。
      await pumpBar(tester);
      // 这个调用本身就是断言：还在 repeat 的话它会一直泵到超时。
      await tester.pumpAndSettle();
      expect(find.byKey(ListenRecordBar.ringKey), findsNothing);
    });

    testWidgets('系统关动画时扫描环仍转，避免误认为卡死（12-17 Legend）', (tester) async {
      await pumpBar(tester, loading: true, reduceMotion: true);
      expect(find.byKey(ListenRecordBar.ringKey), findsOneWidget);
      // Legend 把三种动画缩放全设成 0，disableAnimations=true；加载环仍必须转。
      expect(tester.hasRunningAnimations, isTrue);
    });
  });
}
