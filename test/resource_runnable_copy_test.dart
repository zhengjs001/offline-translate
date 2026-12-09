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

/// 卡片上的能力声明必须和门控同口径。
///
/// 改之前：「可运行」是 l10n 里写死的静态文案（`res.asr.m3s` / `mt1.m3i`），
/// 与 `canRun` 毫无关系。低内存机型上会出现同一张卡一边写「可运行」、一边点
/// 下载弹「设备内存不足，无法运行该资源包」——iOS 3779 撞安卓口径门槛
/// （asr 4500 / tts 5000 / mt 4000）时就是这么互相打脸，用户直接截图报障。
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

  testWidgets('低内存机型：ASR 与 ML Kit 卡改口成「内存不足」', (tester) async {
    await pumpResources(tester, ramMb: 2000); // 低于所有门槛
    await tester.pumpAndSettle();

    expect(find.text('可运行'), findsNothing,
        reason: '被门控拦下时不能还写着可运行');
    // ASR 卡与 MT 卡（当前选中 ML Kit）各一处。
    expect(find.text('内存不足'), findsNWidgets(2));
  });

  testWidgets('低内存机型 + 选中 Qwen3：MT 卡写出门槛数字', (tester) async {
    final state = await pumpResources(tester, ramMb: 2000);
    await state.setMtEngine(MtEngine.qwen3);
    await tester.pumpAndSettle();

    // 整包才有「需 N GB」：只写「内存不足」用户不知道自己差多少（FR-5）。
    expect(find.text('需 4 GB'), findsOneWidget, reason: 'mt1 门槛 4000 MB');
  });

  testWidgets('内存充足：仍显示「可运行」，不无谓地打成不可用', (tester) async {
    await pumpResources(tester, ramMb: 8000);
    await tester.pumpAndSettle();

    expect(find.text('内存不足'), findsNothing);
    expect(find.text('可运行'), findsNWidgets(2));
  });

  testWidgets('iOS 3779（含平台折算）：4GB iPhone 不再被判内存不足', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await pumpResources(tester, ramMb: 3779);
      await tester.pumpAndSettle();

      expect(find.text('内存不足'), findsNothing,
          reason: '3779 × 折算后应能跑 ASR 4500 / TTS 5000 / MT 4000');
      expect(find.text('可运行'), findsNWidgets(2));
    } finally {
      // 必须在测试体内复位：flutter_test 在 body 结束后立刻校验 foundation
      // 调试变量，放在 addTearDown 里已经太晚。
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
