import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_links.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';

/// 首启协议弹窗（合规回归）：未同意不得进入主界面，同意后要落盘。
void main() {
  Future<void> pump(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(OfflineTranslateApp(state: state));
    await tester.pump();
  }

  Future<AppState> stateWith(KeyValueStore store) async {
    final s = AppState();
    await s.bindStore(store);
    return s;
  }

  testWidgets('首次启动：弹协议弹窗，未同意不进主界面', (tester) async {
    final store = MemoryStore();
    await pump(tester, await stateWith(store));

    expect(find.text('用户协议及隐私政策'), findsOneWidget, reason: '首启必须弹出协议弹窗');
    expect(find.text('同意'), findsOneWidget);
    expect(find.text('不同意'), findsOneWidget);
    expect(find.text('添加设备'), findsNothing, reason: '未同意前不得进入主界面');

    await tester.tap(find.text('同意'));
    await tester.pumpAndSettle();

    expect(find.text('添加设备'), findsOneWidget, reason: '同意后应进入首页');
    expect(store.values['legal.consent'], AppLinks.consentVersion,
        reason: '同意状态必须落盘，否则每次启动都会弹');
  });

  testWidgets('已同意当前版本：直接进首页，不再弹', (tester) async {
    final store = MemoryStore({'legal.consent': AppLinks.consentVersion});
    await pump(tester, await stateWith(store));

    expect(find.text('用户协议及隐私政策'), findsNothing);
    expect(find.text('添加设备'), findsOneWidget);
  });

  testWidgets('同意的是旧版协议：仍然要重新弹', (tester) async {
    final store = MemoryStore({'legal.consent': '2020-01-01'});
    await pump(tester, await stateWith(store));

    expect(find.text('用户协议及隐私政策'), findsOneWidget,
        reason: '协议升版必须重新取得同意');
    expect(find.text('添加设备'), findsNothing);
  });

  testWidgets('不同意：不进入主界面，给出说明而不是静默卡住', (tester) async {
    final store = MemoryStore();
    await pump(tester, await stateWith(store));

    await tester.tap(find.text('不同意'));
    await tester.pumpAndSettle();

    // 测试环境不是 Android，走「告知后由用户自行关闭」的分支
    expect(find.text('需要先同意才能使用'), findsOneWidget);
    expect(store.values['legal.consent'], isNull, reason: '拒绝不得写入同意状态');
    expect(find.text('添加设备'), findsNothing);
  });
}
