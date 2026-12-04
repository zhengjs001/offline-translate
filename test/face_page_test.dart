import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/router.dart';
import 'package:offline_translate/core/app_state.dart';
import 'package:offline_translate/engine/asr/asr_service.dart';
import 'package:offline_translate/features/shared/proto_icon.dart';

/// 面对面页的交互契约。
///
/// 真实管线（录音 → VAD → ASR → MT → TTS）在单测里跑不起来：没有麦克风插件，
/// 也没有 750MB 的模型。这里守的是**门控与文案**——没模型时不许假装在录音，
/// 按钮上的语言名必须跟着语言对走。
Future<void> pumpFace(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
  await tester.pump();
  final navigator = (tester.element(find.byType(Navigator)) as StatefulElement).state;
  (navigator as NavigatorState).pushNamed(AppRoutes.face);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    // 单例跨用例复用：每个用例从「未就绪」开始，才不会互相污染。
    AsrService.instance.debugReset();
  });

  testWidgets('空态：两个麦克风按钮按当前语言对显示', (tester) async {
    final state = AppState()..prepareReady();
    await pumpFace(tester, state);

    expect(find.text('点击下方麦克风，开始对话翻译'), findsOneWidget);
    // 底部两张卡片只写语种（不再带「我 / 对方」前缀），语种栏写的是同一对词，
    // 所以每个语言名各出现两次：语种栏一次 + 对应那张卡一次。
    // 面对面是双向对话，语种栏是双箭头（swap 图标）
    expect(find.text('中文'), findsNWidgets(2));
    expect(find.text('English'), findsNWidgets(2));
  });

  testWidgets('换了语种，按钮上的语言名跟着变（不是写死的「中文」）', (tester) async {
    final state = AppState()..prepareReady();
    await pumpFace(tester, state);

    state.setLang(AppRoutes.face, src: 'en', tgt: 'ja');
    await tester.pumpAndSettle();

    // 左卡跟着源语变成 English、右卡跟着目标语变成日语；语种栏同名各一次。
    expect(find.text('English'), findsNWidgets(2));
    expect(find.text('日语'), findsNWidgets(2));
    expect(find.text('我 · English'), findsNothing, reason: '旧前缀不能残留');
  });

  testWidgets('没有语音模型时点麦克风只给提示，不会进入「正在听」', (tester) async {
    final state = AppState()..prepareReady();
    await pumpFace(tester, state);

    // 卡片文字与语种栏重名，最后一个是底部左卡（语种栏在页面顶部）。
    await tester.tap(find.text('中文').last);
    await tester.pump(const Duration(milliseconds: 120));

    final hinted = find.text('请先下载 ASR 资源包').evaluate().isNotEmpty ||
        find.text('语音模型加载中…').evaluate().isNotEmpty ||
        find.text('ASR 资源包不完整，请到资源包管理中删除后重新下载').evaluate().isNotEmpty;
    expect(hinted, isTrue, reason: '没模型必须明确告诉用户，而不是静默什么都不发生');
    expect(find.text('正在听…'), findsNothing,
        reason: '模型没就绪却显示在听，是骗人');

    // toast 自带 1.8s 定时器，测试结束前要走完，否则会被判「Timer 仍挂起」。
    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('面对面页的返回走 AppNav，不直接 pop', (tester) async {
    final state = AppState()..prepareReady();
    await pumpFace(tester, state);

    // 空对话没有未保存内容：直接回首页，不该弹「保存到历史」。
    await tester.tap(
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back'),
    );
    await tester.pumpAndSettle();
    expect(find.text('面对面翻译'), findsNothing, reason: '应该已经离开面对面页');
  });
}
