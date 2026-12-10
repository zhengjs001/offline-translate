import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_nav.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

/// 15 号文档：MT 整包未就绪时四页入口门控 + iOS 隐藏 TTS 卡片。
///
/// 钉住三件最容易回归的事：
/// 1. resNeeds 四页都含 mt1（旧代码文字/拍照是空集 → 永远放行）；
/// 2. iOS 剔除 tts 依赖、隐藏 TTS 卡片（Q3/Q6），Android 保留；
/// 3. 门控文案按 MT 三态 + 是否同时缺 tts 选对 key（§4.4）。
void main() {
  tearDown(() => KunjingAiPlatform.debugIsIOS = null);

  void asAndroid() => KunjingAiPlatform.debugIsIOS = false;
  void asIOS() => KunjingAiPlatform.debugIsIOS = true;

  group('依赖矩阵 needsFor', () {
    test('Android：四页都含 mt1，文字含 tts、拍照不含', () {
      asAndroid();
      expect(AppNav.needsFor(AppRoutes.text), {'mt1', 'tts'});
      expect(AppNav.needsFor(AppRoutes.camera), {'mt1'});
      expect(AppNav.needsFor(AppRoutes.listen), {'asr', 'tts', 'mt1'});
      expect(AppNav.needsFor(AppRoutes.face), {'asr', 'tts', 'mt1'});
    });

    test('iOS：剔除 tts，mt1 / asr 保留', () {
      asIOS();
      expect(AppNav.needsFor(AppRoutes.text), {'mt1'}, reason: 'iOS 文字页只依赖 MT（Q7）');
      expect(AppNav.needsFor(AppRoutes.camera), {'mt1'});
      expect(AppNav.needsFor(AppRoutes.listen), {'asr', 'mt1'});
      expect(AppNav.needsFor(AppRoutes.face), {'asr', 'mt1'});
      expect(AppNav.needsFor(AppRoutes.text).contains('tts'), isFalse);
    });
  });

  group('missingPkgs 按状态表算缺口', () {
    test('MT idle+tts done → 只缺 mt1；全部 done → 空集', () {
      asAndroid();
      final s = AppState();
      addTearDown(s.dispose);
      // 初始：asr/tts/mt1 全 idle
      expect(AppNav.missingPkgs(s, AppNav.needsFor(AppRoutes.text)), {'mt1', 'tts'});
      s.setPkgStatusForTest('mt1', PkgStatus.done);
      expect(AppNav.missingPkgs(s, AppNav.needsFor(AppRoutes.text)), {'tts'});
      s.setPkgStatusForTest('tts', PkgStatus.done);
      expect(AppNav.missingPkgs(s, AppNav.needsFor(AppRoutes.text)), isEmpty);
    });
  });

  group('门控文案（英文界面，按 key 断言）', () {
    /// 构造一个只有 SDK 页的壳，直接驱动 go() 到文字页，观察弹窗文本。
    Future<(WidgetTester, AppState)> pumpEn(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      KunjingAiRuntime.state = state;
      addTearDown(() {
        KunjingAiRuntime.reset();
        state.dispose();
      });
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: KunjingAiTranslateKit.supportedLocales,
        localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
        home: KunjingAiTranslateKit.wrap(
          child: Builder(builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => AppNav.go(context, AppRoutes.text),
              child: const Text('go-text'),
            ),
          )),
        ),
      ));
      await tester.pump();
      return (tester, state);
    }

    testWidgets('MT idle（tts done）：标题共用 + idle 副标题，无百分比', (tester) async {
      asAndroid();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('tts', PkgStatus.done); // 只缺 mt1，排除 AndTts 分支
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(find.text('Translation Model Not Downloaded'), findsOneWidget);
      expect(
        find.text('The offline translation model is about 542 MB. Download it before using translation.'),
        findsOneWidget,
      );
      expect(find.textContaining('%'), findsNothing, reason: 'idle 不显示百分比');
    });

    testWidgets('MT downloading + tts 也缺：dlAndTts 合并文案，只弹一个', (tester) async {
      asAndroid();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('mt1', PkgStatus.downloading);
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(find.text('Translation Model Not Downloaded'), findsOneWidget);
      expect(
        find.textContaining('downloading (0%)'),
        findsOneWidget,
        reason: '下载中文案带百分比，且不出现第二个 tts 弹窗',
      );
      expect(find.text('Speech Pack Not Ready'), findsNothing);
    });

    testWidgets('MT paused：paused 副标题带百分比', (tester) async {
      asAndroid();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('tts', PkgStatus.done);
      state.setPkgStatusForTest('mt1', PkgStatus.paused);
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('paused (0%)'),
        findsOneWidget,
      );
    });

    testWidgets('MT done 只缺 tts（Android）：语音包文案', (tester) async {
      asAndroid();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('mt1', PkgStatus.done);
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(find.text('Speech Pack Not Ready'), findsOneWidget);
      expect(find.text('Translation Model Not Downloaded'), findsNothing);
    });

    testWidgets('iOS：文字页 MT 就绪即放行，不因 tts 缺失拦截', (tester) async {
      asIOS();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('mt1', PkgStatus.done);
      // tts 仍 idle —— iOS 不该因此拦文字页
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(find.text('Translation Model Not Downloaded'), findsNothing);
      expect(find.text('Speech Pack Not Ready'), findsNothing);
      expect(find.text('Text Translation'), findsWidgets, reason: '应真正进入文字页');
    });

    testWidgets('iOS：MT 未就绪仍拦，但副标题不提 tts', (tester) async {
      asIOS();
      final (t, state) = await pumpEn(tester);
      state.setPkgStatusForTest('tts', PkgStatus.done);
      await t.tap(find.text('go-text'));
      await t.pumpAndSettle();
      expect(find.text('The offline translation model is about 542 MB. Download it before using translation.'),
          findsOneWidget);
      expect(find.textContaining('speech pack'), findsNothing, reason: 'iOS 退化为纯 MT 文案');
    });
  });

  group('资源页 TTS 卡片显隐', () {
    Future<void> pumpRes(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      KunjingAiRuntime.state = state;
      addTearDown(() {
        KunjingAiRuntime.reset();
        state.dispose();
      });
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: KunjingAiTranslateKit.supportedLocales,
        localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
        home: KunjingAiTranslateKit.wrap(child: const ResourcesPage()),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('Android 显示语音合成卡片', (tester) async {
      asAndroid();
      await pumpRes(tester);
      expect(find.text('语音合成 TTS'), findsWidgets);
    });

    testWidgets('iOS 隐藏语音合成卡片，但保留 ASR 与 MT', (tester) async {
      asIOS();
      await pumpRes(tester);
      expect(find.text('语音合成 TTS'), findsNothing, reason: 'Q6：iOS 不显示 TTS 卡片');
      expect(find.text('语音识别 ASR'), findsWidgets, reason: 'Q8：ASR 卡片照常显示');
      expect(find.text('翻译引擎 MT'), findsWidgets, reason: 'MT 卡片照常显示');
    });
  });

  group('iOS 批量下载跳过 tts', () {
    test('batchDownload 在 iOS 不启动 tts', () {
      asIOS();
      final s = AppState();
      addTearDown(s.dispose);
      s.batchDownload();
      expect(s.status('asr'), PkgStatus.downloading);
      expect(s.status('tts'), PkgStatus.idle, reason: 'iOS 不下载神经 TTS 包');
    });

    test('Android 批量下载照常启动 tts', () {
      asAndroid();
      final s = AppState();
      addTearDown(s.dispose);
      s.batchDownload();
      expect(s.status('asr'), PkgStatus.downloading);
      expect(s.status('tts'), PkgStatus.downloading);
    });
  });
}
