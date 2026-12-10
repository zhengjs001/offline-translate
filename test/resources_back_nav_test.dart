import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/features/consent/consent_page.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_scaffold.dart';

/// 资源页左上角返回箭头必须真的能退出去（build 27 真机反馈）。
///
/// 症状：点「同声听译」→ 弹「离线资源未下载」→ 点「去下载」进资源包管理，
/// 左上角返回**点了毫无反应**，同页其它按钮（暂停 / 取消）都正常。
///
/// 根因链（12-07 的 `3b91b44` 把返回从「跳首页」改成「出栈」，同一次改动里
/// 门控又用 `pushReplacement` 进资源页）：
///   1. `AppNav.go` 的资源门控把**上一页整个换掉**，栈里只剩资源页；
///   2. `AppNav.back` 的 `navigator.canPop()` 于是为 false，静默 `return false`
///      —— 按钮彻底装死。
///
/// 栈深 1 只在「清空全部数据 → 同意页」之后出现（`resetTo` 会清栈；正常首启
/// 因为 `initialRoute` 会生成 `/` + `/s-home` 两层，反而是 2 层），所以下面
/// 第一条用例把栈造成 1 层再来复现。
void main() {
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  Future<AppState> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final state = AppState()..connectDevice(); // 只连设备、不预置资源包 → 命中资源门控
    await tester.pumpWidget(OfflineTranslateApp(state: state));
    await tester.pumpAndSettle();
    return state;
  }

  Future<void> tapBack(WidgetTester tester) async {
    final back = find
        .descendant(of: find.byType(ProtoTopNav), matching: find.byType(GestureDetector))
        .first;
    await tester.tap(back);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// 门控分支会顺带 batchDownload()，桩 ticker 每 350ms 一帧 + toast 挂 1.8s 定时器：
  /// 不排干净收尾就撞 `!timersPending`。
  Future<void> drain(WidgetTester tester, AppState state) async {
    state.cancelDownload('asr');
    state.cancelDownload('tts');
    await tester.pump(const Duration(seconds: 2));
  }

  testWidgets('清过数据（栈深 1）后走资源门控，返回能退回首页', (tester) async {
    final state = await pumpApp(tester);

    // 复刻「清空全部数据」：`AppNav.resetTo(consent)` 是 pushAndRemoveUntil，
    // 整条栈清空只剩同意页 —— 此后首页就是栈底。
    final nav = Navigator.of(tester.element(find.byType(Scaffold).first));
    nav.pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const ConsentPage()),
      (route) => false,
    );
    await tester.pumpAndSettle();
    expect(nav.canPop(), isFalse, reason: '清栈后同意页应是唯一一层');

    await tester.tap(find.text('同意'));
    await tester.pumpAndSettle();
    expect(nav.canPop(), isFalse, reason: 'AppNav.replace 换掉同意页，首页仍是栈底');

    await tester.tap(find.text('同声听译').first);
    await tester.pumpAndSettle();
    // 门控按钮文案 2026-12-10 起统一为「去资源包」（15 号文档 Q5）
    await tester.tap(find.text('去资源包'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ResourcesPage), findsOneWidget);

    // 门控进入必须留得下上一页，否则退无可退（原来这里是 pushReplacement）。
    expect(nav.canPop(), isTrue, reason: '门控把上一页换掉了');

    await tapBack(tester);
    expect(find.byType(ResourcesPage), findsNothing, reason: '门控进入后返回是死键');
    expect(find.text('同声听译'), findsWidgets, reason: '退出后应回到首页');

    await drain(tester, state);
  });

  testWidgets('资源页是栈底时，返回回落首页而不是装死', (tester) async {
    final state = AppState()..prepareReady();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pumpAndSettle();

    final nav = Navigator.of(tester.element(find.text('同声听译').first));
    nav.pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const ResourcesPage()),
      (route) => false,
    );
    await tester.pumpAndSettle();
    expect(nav.canPop(), isFalse, reason: '这一层就是栈底');

    await tapBack(tester);
    expect(find.byType(ResourcesPage), findsNothing, reason: '栈底时返回不能毫无反应');

    await drain(tester, state);
  });
}
