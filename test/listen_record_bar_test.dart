import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/features/listen/listen_record_bar.dart';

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
}
