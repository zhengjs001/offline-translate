import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

/// 假引擎：只关心下载编排，翻译一律失败（本测试不跑翻译链路）。
class _FakeEngine implements TranslatorEngine {
  _FakeEngine({this.failAt, this.failure = ModelDownloadOutcome.noTraffic});

  /// 第几次下载返回失败（1 基）；null 表示全部成功。
  final int? failAt;
  final ModelDownloadOutcome failure;

  final List<String> downloads = [];
  final List<bool> forces = [];

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => false;

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async {
    downloads.add(targetLang);
    forces.add(force);
    if (failAt != null && downloads.length == failAt) return failure;
    return ModelDownloadOutcome.success;
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async =>
      const TranslateResult.fail(TranslateFailure.unknown);

  @override
  Future<void> dispose() async {}
}

Future<AppState> _pumpResources(WidgetTester tester, TranslatorEngine engine) async {
  tester.view.physicalSize = const Size(390, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final state = AppState();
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
      home: ResourcesPage(engine: engine),
    ),
  ));
  await tester.pumpAndSettle();
  return state;
}

/// 把「一键下载全部」滚进视口（MT 卡片在资源页中下部）。
Future<void> _tapBatch(WidgetTester tester) async {
  final btn = find.text('一键下载全部');
  await tester.scrollUntilVisible(btn, 300, scrollable: find.byType(Scrollable).first);
  await tester.pumpAndSettle();
  await tester.tap(btn);
  // 批量是串行 await，逐个 pump 让每个语种的 Future 结算。
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// toast 自带 1.8s 定时移除；测试结束前必须让它跑完，否则报「Timer is still pending」。
Future<void> _drainToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

void main() {
  // 网络探测在 fake_async 下会挂起；本文件只测批量编排，一律视为在线。
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  testWidgets('一键下载多语种：串行跑完所有未安装语种', (tester) async {
    final engine = _FakeEngine();
    final state = await _pumpResources(tester, engine);

    await _tapBatch(tester);

    expect(engine.downloads.length, Languages.available().length);
    expect(engine.downloads.toSet().length, engine.downloads.length, reason: '不应重复下载同一语种');
    // 全部成功后每个语种只剩「已下载」态，按钮回到「一键下载全部」。
    expect(find.text('一键下载全部'), findsOneWidget);
    expect(find.text('已下载'), findsNWidgets(Languages.available().length));
    state.langRetry.cancelAll();
    await _drainToast(tester);
  });

  testWidgets('一键下载多语种：遇到无流量立刻中止，不再空等后续语种', (tester) async {
    final engine = _FakeEngine(failAt: 2);
    final state = await _pumpResources(tester, engine);

    await _tapBatch(tester);

    expect(engine.downloads.length, 2, reason: '第 2 个语种 noTraffic 后应立刻停');
    // 只有第 1 个语种留下「已下载」，第 2 个退回可重试态。
    expect(find.text('已下载'), findsOneWidget);
    expect(find.text('一键下载全部'), findsOneWidget);
    // 失败项进了 App 级的自动重试队列（30s 后才跑），测试里必须收掉，
    // 否则收尾会报 pending timer。
    expect(state.langRetry.isActive(engine.downloads.last), isTrue,
        reason: 'noTraffic 应该进重试队列，而不是让用户自己回来补点');
    state.langRetry.cancelAll();
    await _drainToast(tester);
  });

  testWidgets('一键下载多语种：引擎不可用时报降级而不是假装成功', (tester) async {
    final engine = _FakeEngine(failAt: 1, failure: ModelDownloadOutcome.unsupported);
    final state = await _pumpResources(tester, engine);

    await _tapBatch(tester);

    expect(engine.downloads.length, 1);
    expect(find.text('已下载'), findsNothing);
    // 设备级失败重试无意义，不该占用重试队列。
    expect(state.langRetry.isActive(engine.downloads.single), isFalse,
        reason: 'unsupported 重试一百次也是同一个结果');
    state.langRetry.cancelAll();
    await _drainToast(tester);
  });
}
