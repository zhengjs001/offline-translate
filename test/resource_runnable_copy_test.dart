import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

import 'support/system_channel_stub.dart';

/// 资源页改版（2026-12-13）：九格只写优点词，门槛/规格字全部从卡片移除。
///
/// 改之前：第三格写「可运行 / 内存不足 / 需 3 GB」，与 `canRun` 联动改口。
/// 改之后：格子只留一行大字（识别准确 / 实时转写 / 离线可用 …），机型门槛
/// 只在 `canRun` 里拦着（低内存点下载置灰 + 提示），不再占格子写数字。
/// 本文件守住这条线：卡片不出现门槛字，但门控本身仍生效。
///
/// 用空引擎而不是 `MlkitTranslatorEngine`：后者要走
/// `google_mlkit_on_device_translator` 通道，测试进程里没人回包，只能靠 5s
/// 超时收敛，留下的悬挂 Timer 会让用例收尾失败（这是踩过的坑）。
class _NoopEngine implements TranslatorEngine {
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> isModelDownloaded(String targetLang) async => false;
  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async =>
      ModelDownloadOutcome.unsupported;
  @override
  Future<TranslateResult> translate(String text,
          {required String sourceLang, required String targetLang}) async =>
      const TranslateResult.ok('');
  @override
  Future<void> dispose() async {}
}

void main() {
  setUp(() {
    NetworkProbe.overrideForTest = () async => true;
  });
  tearDown(() {
    NetworkProbe.overrideForTest = null;
    restoreSystemChannelStub();
  });

  Future<AppState> pumpResources(
    WidgetTester tester, {
    required int ramMb,
  }) async {
    installSystemChannelStub(hasGms: true);
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()
      ..configureDeviceLimits(
        ramMb: ramMb,
        minRamByUiId: const {'asr': 4500, 'tts': 5000, 'mt1': 4000},
      );

    await tester.pumpWidget(AppScope(
      state: state,
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('zh'),
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: const [
          AppStringsDelegate(),
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: ResourcesPage(engine: _NoopEngine()),
      ),
    ));
    await tester.pumpAndSettle();
    return state;
  }

  // 九格优点词：无论机型，卡片上只有这些大字，不再有门槛/规格字。
  const _advice = [
    '识别准确', '实时转写', '离线可用', // ASR
    '快速合成', '自然音色', '高清音质', // TTS
    '翻译地道', '离线翻译', '准确自然', // MT
  ];
  const _gone = ['可运行', '内存不足', '需 3 GB', '需 5 GB', '机型门槛', '多语种', '32 种可播', '119 语言', '44.1 kHz', '约 705 MB'];

  void expectAdviceOnly({bool includeTts = true}) {
    for (final t in _advice) {
      if (!includeTts && _advice.indexOf(t) >= 3 && _advice.indexOf(t) < 6) continue; // iOS 无 TTS 卡
      expect(find.text(t), findsOneWidget, reason: '优点格 $t 必须在卡片上');
    }
    for (final t in _gone) {
      expect(find.text(t), findsNothing, reason: '门槛/规格字 $t 已按改版从卡片移除');
    }
  }

  testWidgets('低内存机型：卡片只写优点词，不再写「内存不足 / 需 N GB」', (tester) async {
    await pumpResources(tester, ramMb: 2000); // 低于所有门槛
    await tester.pumpAndSettle();

    expectAdviceOnly();
    // 门控仍生效：三个下载按钮都被置灰（Opacity 0.5），不能因为文案删了就放行。
    final faded = find.byWidgetPredicate(
      (w) => w is Opacity && w.opacity < 1 && w.child is GestureDetector,
    );
    expect(faded, findsNWidgets(3), reason: '低内存三包下载按钮都应置灰');
  });

  testWidgets('内存充足：九格仍是同样优点词，门槛字不回来', (tester) async {
    await pumpResources(tester, ramMb: 8000);
    await tester.pumpAndSettle();

    expectAdviceOnly();
    final faded = find.byWidgetPredicate(
      (w) => w is Opacity && w.opacity < 1 && w.child is GestureDetector,
    );
    expect(faded, findsNothing, reason: '内存充足时按钮不应置灰');
  });

  testWidgets('iOS 3779（含平台折算）：卡片文案与安卓一致，按钮不置灰', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await pumpResources(tester, ramMb: 3779);
      await tester.pumpAndSettle();

      expectAdviceOnly(includeTts: false); // iOS 的 TTS 卡整卡不显示
      final faded = find.byWidgetPredicate(
        (w) => w is Opacity && w.opacity < 1 && w.child is GestureDetector,
      );
      expect(faded, findsNothing,
          reason: '3779 × 折算后应能跑 ASR 4500 / MT 4000，按钮不置灰');
    } finally {
      // 必须在测试体内复位：flutter_test 在 body 结束后立刻校验 foundation
      // 调试变量，放在 addTearDown 里已经太晚。
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
