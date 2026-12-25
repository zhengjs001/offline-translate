import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/host_routes.dart';
import 'package:offline_translate/core/bt_service.dart';
import 'package:offline_translate/features/noise/noise_audio.dart';
import 'package:offline_translate/features/noise/noise_controller.dart';
import 'package:offline_translate/features/about/about_page.dart';
import 'package:offline_translate/features/about/contact_page.dart';
import 'package:offline_translate/features/about/legal_page.dart';
import 'package:offline_translate/features/me/language_page.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_service.dart';

/// 12-25 改版核心行为回归（Q1–Q6）：
///   * 宿主色板按 themeMode 注入，客户默认色板零影响；
///   * 新首页两态 + 真缓存清理保留模型/历史/偏好；
///   * 白噪音状态 App 级持有，切 Tab 不中断、进翻译页 / TTS 播报自动暂停并恢复。
const _btChannel = MethodChannel('yileme/bt');

Map<String, Object?> _btState({required bool connected}) => <String, Object?>{
      'supported': true,
      'enabled': true,
      'permission': true,
      'connected': connected,
      if (connected) 'name': 'ERAZER XP1-BOX',
      if (connected) 'mac': 'A4:CF:12:34:56:78',
      'battery': connected ? 100 : -1,
    };

Future<void> _pumpApp(
  WidgetTester tester, {
  AppState? state,
  RecordingNoiseAudio? audio,
  bool connected = false,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_btChannel, (call) async {
    if (call.method != 'status') return null;
    return _btState(connected: connected);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_btChannel, null));

  final appState = state ?? AppState();
  final bt = BtService();
  if (appState.device == null) appState.attachDevice(bt);
  await tester.pumpWidget(OfflineTranslateApp(
    skipConsent: true,
    state: appState,
    noiseAudio: audio,
  ));
  await tester.pump();
  if (identical(appState.device, bt)) await bt.start();
  await tester.pump();
}

void main() {
  testWidgets('Q6 色板：浅色黑主色 / 深色浅主色，随 themeMode 切换', (tester) async {
    await _pumpApp(tester);
    final ctx = tester.element(find.text('设备'));
    expect(Tokens.of(ctx).accent, const Color(0xFF242424));
    expect(Tokens.of(ctx).bg, const Color(0xFFFFFFFF));

    AppScope.of(ctx).setTheme(ThemeMode.dark);
    await tester.pumpAndSettle();
    final darkCtx = tester.element(find.text('设备'));
    expect(Tokens.of(darkCtx).accent, const Color(0xFFF1F0F5));
    expect(Tokens.of(darkCtx).bg, const Color(0xFF161618));
    expect(Tokens.of(darkCtx).panel2, const Color(0xFF2A2B30));
  });

  testWidgets('首页未连接态：居中标题「设备」+ 添加设备 + 六宫格', (tester) async {
    await _pumpApp(tester);
    expect(find.text('设备'), findsOneWidget);
    expect(find.text('添加设备'), findsOneWidget);
    // 胶囊按钮的文字必须在 42 高容器内两轴居中（不能默认顶对齐偏上），
    // 且胶囊保持 shrink-wrap 宽度（112~220），不能撑满整行
    final btnFinder = find.ancestor(
      of: find.text('添加设备'),
      matching: find.byType(Container),
    ).first;
    final btn = tester.widget<Container>(btnFinder);
    expect(btn.constraints?.minWidth, 112);
    expect(btn.alignment, Alignment.center);
    final btnSize = tester.getSize(btnFinder);
    expect(btnSize.height, 42);
    expect(btnSize.width, greaterThanOrEqualTo(112));
    expect(btnSize.width, lessThan(220));
    expect(find.text('同传听译'), findsOneWidget);
    expect(find.text('资源包'), findsOneWidget);
    expect(find.text('已连接'), findsNothing);
  });

  testWidgets('首页已连接态：设备名 / 蓝色已连接 / 电量 / MAC', (tester) async {
    await _pumpApp(tester, connected: true);
    expect(find.text('设备'), findsOneWidget);
    expect(find.text('ERAZER XP1-BOX'), findsOneWidget);
    expect(find.text('已连接'), findsWidgets);
    expect(find.text('100%'), findsOneWidget);
    expect(find.text('MAC A4:CF:12:34:56:78'), findsOneWidget);
    expect(find.text('添加设备'), findsNothing);
  });

  testWidgets('Q5 白噪音切 Tab 不中断；进听译自动暂停、返回恢复', (tester) async {
    final audio = RecordingNoiseAudio();
    // 资源就绪：进听译页不被资源门控拦下，才走得到路由策略暂停
    await _pumpApp(tester, state: AppState()..prepareReady(), audio: audio);
    final ctx = tester.element(find.text('白噪音').last);
    final noise = NoiseScope.maybeOf(ctx)!;

    await tester.tap(find.text('白噪音').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(noise.playing, isTrue);
    expect(audio.played, ['rain']);

    // 切回首页：App 级状态保持，不中断
    await tester.tap(find.text('首页').last);
    await tester.pumpAndSettle();
    expect(noise.playing, isTrue);
    expect(audio.stopCount, 0);

    // 进同声听译：自动暂停
    await tester.tap(find.text('同传听译').first);
    await tester.pumpAndSettle();
    expect(noise.playing, isFalse);
    expect(noise.pausedByPolicy, isTrue);
    expect(audio.stopCount, 1);

    // 返回首页：自动恢复
    await tester.tapAt(const Offset(32, 68));
    await tester.pumpAndSettle();
    expect(noise.playing, isTrue);
    expect(noise.pausedByPolicy, isFalse);
    expect(audio.played, ['rain', 'rain']);
  });

  testWidgets('Q5 TTS 播报时自动暂停白噪音，结束后恢复', (tester) async {
    final audio = RecordingNoiseAudio();
    // 资源就绪：进听译页不被资源门控拦下，才走得到路由策略暂停
    await _pumpApp(tester, state: AppState()..prepareReady(), audio: audio);
    final ctx = tester.element(find.text('白噪音').last);
    final noise = NoiseScope.maybeOf(ctx)!;

    await tester.tap(find.text('白噪音').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(noise.playing, isTrue);

    TtsService.instance.speaking.value = const TtsUtterance('测试播报', 'test');
    await tester.pump();
    expect(noise.playing, isFalse);
    expect(noise.pausedByPolicy, isTrue);
    expect(audio.stopCount, 1);

    TtsService.instance.speaking.value = null;
    await tester.pump();
    expect(noise.playing, isTrue);
    expect(audio.played, ['rain', 'rain']);
  });

  testWidgets('Q3 清理缓存：真清缓存但保留协议/历史/资源包状态，不回同意页', (tester) async {
    final state = AppState()..prepareReady();
    await state.acceptConsent();
    state.addHistory(const HistoryEntry(
      type: '文字翻译',
      summary: '文字翻译 · 中文→English',
      meta: '1 句 · 18:30',
      src: '测试原文',
      mt: 'Test MT',
      key: 'cache-keep-history',
    ));
    await _pumpApp(tester, state: state);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    expect(find.text('通用'), findsOneWidget);
    expect(find.text('服务与支持'), findsOneWidget);

    await tester.tap(find.text('清理缓存').first);
    // 测量有 3s 兜底超时（测试宿主上 path_provider 通道不回包）
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除'));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();

    expect(find.text('缓存已清理'), findsOneWidget);
    expect(find.text('0 MB'), findsOneWidget);
    expect(state.consentGranted, isTrue, reason: '清缓存不能把协议同意状态清掉');
    expect(state.history, hasLength(1), reason: '翻译记录必须保留');
    expect(state.status('asr'), PkgStatus.done, reason: '资源包状态必须保留');
    expect(find.text('我的'), findsWidgets, reason: '不能跳回首启同意页');

    // 冲掉 toast 的 1.8s 定时器
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('「我的」四个二级页均支持右滑返回', (tester) async {
    await _pumpApp(tester);
    final nav = Navigator.of(tester.element(find.text('设备')));

    for (final entry in <(String, Widget)>[
      ('界面语言', const LanguagePage()),
      ('关于', const AboutPage()),
      ('联系我们', const ContactPage()),
      ('用户协议', LegalPage.terms()),
      ('隐私政策', LegalPage.privacy()),
    ]) {
      nav.push(MaterialPageRoute<void>(builder: (_) => entry.$2));
      await tester.pumpAndSettle();
      expect(find.text(entry.$1), findsWidgets, reason: '${entry.$1} 未打开');

      // 从左侧右滑 ≥64px 触发 ProtoBackSwipe 返回
      await tester.dragFrom(const Offset(20, 400), const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(find.text(entry.$1), findsNothing, reason: '${entry.$1} 右滑未返回');
    }
  });
}
