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

/// [available] 模拟整包引擎能否加载（没下 / 损坏时为 false）。
class _PackEngine implements TranslatorEngine {
  _PackEngine({this.available = true});

  final bool available;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => true;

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

  testWidgets('文字页：整包不可用 → 弹整包提示（不再逐语种下载）', (tester) async {
    final engine = _MissingEngine();
    final state = AppState();
    addTearDown(state.dispose);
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
        localizationsDelegates: [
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

    expect(find.text('翻译模型未就绪'), findsOneWidget);
    expect(find.text('去资源包'), findsOneWidget);
    expect(engine.downloads, isEmpty,
        reason: '整包不在弹窗里下载：要去资源页看进度、暂停和续传');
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

  testWidgets('开麦预检：整包未就绪 → 弹整包提示，点掉后不放行录音', (tester) async {
    final engine = _PackEngine(available: false);
    final state = AppState();
    addTearDown(state.dispose);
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

    expect(find.text('翻译模型未就绪'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allowed, isFalse, reason: '整包没下好就开麦，只会录到一堆翻不出来的句子');
  });

  testWidgets('开麦预检：整包就绪 → 直接放行', (tester) async {
    final engine = _PackEngine();
    final state = AppState();
    addTearDown(state.dispose);
    final ctx = await harness(tester, state);

    final allowed =
        await ensureLangPacksReady(ctx, src: 'zh', tgt: 'en', engine: engine, state: state);
    await tester.pumpAndSettle();

    expect(allowed, isTrue);
    expect(find.text('翻译模型未就绪'), findsNothing);
  });

  testWidgets('开麦预检：整机不支持离线 → 不再偷偷放行，引导去资源页', (tester) async {
    final engine = _PackEngine(available: false);
    final state = AppState();
    addTearDown(state.dispose);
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

    expect(find.text('翻译模型未就绪'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(allowed, isFalse);
  });
}
