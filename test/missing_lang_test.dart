import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
import 'package:kunjingai_offline_translate/src/features/shared/missing_lang.dart';
import 'package:kunjingai_offline_translate/src/features/text/text_page.dart';

/// 缺语种模型 → 弹窗点名缺哪个语言 → 「去下载」直接下那个语种。
///
/// 四个翻译页共用 `showMissingLangDialog`，文字页当代表做端到端；
/// 同传 / 面对面走的是同一个弹窗，只是入口在「某句译文落不下来」时。
class _MissingEngine implements TranslatorEngine {
  /// 被要求下载的语种（断言用）。
  final List<String> downloads = <String>[];

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => false;

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async {
    downloads.add(targetLang);
    return ModelDownloadOutcome.success;
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async =>
      const TranslateResult.fail(TranslateFailure.modelMissing, missingLang: 'fr');

  @override
  Future<void> dispose() async {}
}

/// 语种包齐不齐由 [missing] 决定；[available] 模拟「整台设备不支持离线」。
class _PackEngine implements TranslatorEngine {
  _PackEngine({this.available = true, this.missing = const {}});

  final bool available;
  final Set<String> missing;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> isModelDownloaded(String targetLang) async =>
      !missing.contains(targetLang);

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang,
          {bool force = false}) async =>
      ModelDownloadOutcome.success;

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async =>
      const TranslateResult.ok('');

  @override
  Future<void> dispose() async {}
}

void main() {
  test('PipelineA 把「缺哪个语种」透传给页面', () async {
    final r = await PipelineA(_MissingEngine()).translateText(
      '你好',
      sourceLang: 'zh',
      targetLang: 'fr',
    );
    expect(r.failure, TranslateFailure.modelMissing);
    expect(r.missingLang, 'fr', reason: '不知道缺哪个语言就弹不出「缺少法语语言包」');
  });

  testWidgets('文字页：缺法语模型 → 弹「缺少法语语言包」→ 去下载就下法语', (tester) async {
    final engine = _MissingEngine();
    final state = AppState();
    addTearDown(state.dispose);
    // 必须在 hub 创建之前注入，否则 hub 已经绑了真 ML Kit 引擎。
    state.ensureLangHub(engine);
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'fr');

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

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
        home: TextPage(engine: engine),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '你好');
    await tester.tap(find.text('翻译'));
    await tester.pumpAndSettle();

    expect(find.text('缺少法语语言包'), findsOneWidget,
        reason: '标题必须点名语种，不能再用「缺少该语种模型」');
    expect(find.text('去下载'), findsOneWidget);

    await tester.tap(find.text('去下载'));
    // 弹窗关闭 + hub 入队 → 拿到下载任务；用固定帧数推进，避免被 toast 的
    // 自动消失计时器拖成 pumpAndSettle 超时。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(engine.downloads, contains('fr'),
        reason: '「去下载」要真的按这个语种入队，而不是只跳资源页');

    // 收掉 toast 的计时器。
    await tester.pump(const Duration(seconds: 3));
  });

  /// 只为了拿到一个能用的 BuildContext，不做任何渲染。
  Future<BuildContext> harness(WidgetTester tester, AppState state) async {
    late BuildContext ctx;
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
        home: Builder(builder: (c) {
          ctx = c;
          return const SizedBox.shrink();
        }),
      ),
    ));
    await tester.pumpAndSettle();
    return ctx;
  }

  testWidgets('开麦预检：缺中文包 → 先弹窗，点掉后仍不放行录音', (tester) async {
    final engine = _PackEngine(missing: {'zh'});
    final state = AppState();
    addTearDown(state.dispose);
    state.ensureLangHub(engine);
    final ctx = await harness(tester, state);

    bool? allowed;
    unawaited(ensureLangPacksReady(
      ctx,
      src: 'zh',
      tgt: 'en',
      engine: engine,
      state: state,
    ).then((v) => allowed = v));
    await tester.pumpAndSettle();

    expect(find.text('缺少中文语言包'), findsOneWidget,
        reason: '点「开始翻译」/麦克风时就该点名缺的语言，而不是等第一句翻不出来');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allowed, isFalse, reason: '缺包还开麦，只会录到一堆翻不出来的句子');
  });

  testWidgets('开麦预检：两个包都在 → 直接放行', (tester) async {
    final engine = _PackEngine();
    final state = AppState();
    addTearDown(state.dispose);
    state.ensureLangHub(engine);
    final ctx = await harness(tester, state);

    final allowed =
        await ensureLangPacksReady(ctx, src: 'zh', tgt: 'en', engine: engine, state: state);
    await tester.pumpAndSettle();

    expect(allowed, isTrue);
    expect(find.text('缺少中文语言包'), findsNothing);
    expect(find.text('缺少英语语言包'), findsNothing);
  });

  testWidgets('开麦预检：整机不支持离线 → 放行，不推用户去下载', (tester) async {
    final engine = _PackEngine(available: false, missing: {'zh', 'en'});
    final state = AppState();
    addTearDown(state.dispose);
    state.ensureLangHub(engine);
    final ctx = await harness(tester, state);

    final allowed =
        await ensureLangPacksReady(ctx, src: 'zh', tgt: 'en', engine: engine, state: state);
    await tester.pumpAndSettle();

    expect(allowed, isTrue, reason: '无 GMS 是「不支持离线」，让用户下载只会下个空');
    expect(find.text('缺少中文语言包'), findsNothing);
  });
}
