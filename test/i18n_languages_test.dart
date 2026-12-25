import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/host.dart';
import 'package:offline_translate/app/app.dart';

/// 14 种界面语言回归：字典完整性 + 宿主 locale 联动 + 语言列表页。
void main() {
  test('支持 14 种界面语言，且每种字典都覆盖全部 key', () {
    expect(AppStrings.supportedLocales.length, 14);
    expect(
      AppStrings.supportedLocales,
      contains(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')),
    );
    expect(AppLang.values.length, 15, reason: '跟随系统 + 14 种语言');

    final zh = AppStrings(const Locale('zh'));
    final baseline = zh.t('dock.listen');
    expect(baseline, '同传听译');

    for (final lang in AppLang.values) {
      if (lang == AppLang.follow) continue;
      final s = AppStrings(lang.locale!);
      expect(s.langCode, lang == AppLang.zhHant ? 'zh_Hant' : lang.code,
          reason: '${lang.name} 的 locale 归一错误');
      expect(s.t('dock.listen'), isNotEmpty, reason: '${lang.name} 缺译文');
      expect(s.t('dock.listen'), isNot('dock.listen'), reason: '${lang.name} 漏翻');
      expect(s.t('me.uiLangTitle'), isNotEmpty, reason: '${lang.name} 缺标题');
      if (lang != AppLang.en && lang != AppLang.zh && lang != AppLang.zhHant) {
        expect(s.t('dock.listen'), isNot('Interpret'),
            reason: '${lang.name} 不能回落成英文');
      }
    }

    expect(AppStrings(const Locale('ja')).t('dock.listen'), '同時通訳');
    expect(AppStrings(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'))
        .t('dock.listen'), '同步口譯');
    expect(AppStrings(const Locale('ar')).t('online'), 'متصل');
  });

  test('Locale 归一化：繁体脚本 / 港澳台 → zh_Hant，表外 → en', () {
    expect(AppStrings.codeOf(const Locale('zh')), 'zh');
    expect(AppStrings.codeOf(const Locale('zh', 'CN')), 'zh');
    expect(AppStrings.codeOf(const Locale('zh', 'TW')), 'zh_Hant');
    expect(AppStrings.codeOf(const Locale('zh', 'HK')), 'zh_Hant');
    expect(
      AppStrings.codeOf(const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')),
      'zh_Hant',
    );
    expect(AppStrings.codeOf(const Locale('ja', 'JP')), 'ja');
    expect(AppStrings.codeOf(const Locale('xx')), 'en');
    expect(AppStrings.localeOf('zh_Hant').scriptCode, 'Hant');
  });

  testWidgets('切到日语 / 繁中 / 阿语后首页文案随 locale 切换', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final state = AppState();
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pumpAndSettle();
    expect(find.text('同传听译'), findsOneWidget);

    state.setAppLang(AppLang.ja);
    await tester.pumpAndSettle();
    expect(find.text('同時通訳'), findsOneWidget);
    expect(find.text('同传听译'), findsNothing);

    state.setAppLang(AppLang.zhHant);
    await tester.pumpAndSettle();
    expect(find.text('同步口譯'), findsOneWidget);

    state.setAppLang(AppLang.ar);
    await tester.pumpAndSettle();
    expect(find.text(AppStrings(const Locale('ar')).t('dock.listen')), findsOneWidget);

    state.setAppLang(AppLang.zh);
    await tester.pumpAndSettle();
    expect(find.text('同传听译'), findsOneWidget);
  });

  testWidgets('我的 → 语言 打开 14 语言单选列表，点选即切换', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final state = AppState();
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pumpAndSettle();

    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('语言'));
    await tester.pumpAndSettle();

    expect(find.text('界面语言'), findsOneWidget);
    expect(find.text('日本語'), findsOneWidget);
    expect(find.text('한국어'), findsOneWidget);
    expect(find.text('Español'), findsOneWidget);
    expect(find.text('العربية'), findsOneWidget);

    await tester.tap(find.text('日本語'));
    await tester.pumpAndSettle();
    expect(state.appLang, AppLang.ja);
    expect(find.text('表示言語'), findsOneWidget);
  });
}
