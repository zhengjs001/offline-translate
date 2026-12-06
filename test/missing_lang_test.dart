import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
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
}
