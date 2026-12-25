import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';

/// B4 界面语言跟随宿主。
///
/// 客户 App 的语言是他们自己的事（系统设置或他们设置页里的开关），SDK 只有
/// 一个选择：跟着走。这里把「跟着走」的四个关键点钉住 ——
/// 顺序、表外语言落点、文案、语种对联动。
void main() {
  /// 模拟客户壳：语言由上层随时改，SDK 要在不改任何代码的情况下跟上。
  Future<AppState> pumpShell(
    WidgetTester tester, {
    required ValueNotifier<Locale> locale,
    Widget? page,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState();
    // 客户集成时这些值由 `initialize()` 写；测试只需要「装配好了」。
    KunjingAiRuntime.state = state;
    addTearDown(() {
      KunjingAiRuntime.reset();
      state.dispose();
    });

    await tester.pumpWidget(ValueListenableBuilder<Locale>(
      valueListenable: locale,
      builder: (context, loc, child) => MaterialApp(
        locale: loc,
        // 客户抄这两行就接上了（见方案 §2.3）。
        supportedLocales: KunjingAiTranslateKit.supportedLocales,
        localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
        home: KunjingAiTranslateKit.wrap(child: page ?? const _CustomerHome()),
      ),
    ));
    await tester.pump();
    return state;
  }

  test('支持的界面语言是 14 种，第一个仍是 en（表外语言回落英文而不是中文）', () {
    // Flutter 对宿主 locale 不在表里时，回落的是 supportedLocales 的**第一个**。
    // 12-24 起 14 种界面语言全部纳入 SDK（Q2 决定保留整页选择器），
    // 因此这里断言「14 种 + 首项 en」，不再停留在旧的 [en, zh] 两语言口径。
    expect(AppStrings.supportedLocales, hasLength(14));
    expect(AppStrings.supportedLocales.first.languageCode, 'en');
    expect(
      AppStrings.supportedLocales.map((l) => l.languageCode).toList(),
      containsAll(['en', 'zh', 'ja', 'ko', 'es', 'pt', 'fr', 'ar', 'de', 'it', 'ru', 'th', 'vi']),
    );
    // 四个 delegate 一起给：只给自己的字典，Material 控件（日期选择器等）
    // 还是英文，客户一眼能看出「这里面混了两种语言的组件」。
    expect(KunjingAiTranslateKit.localizationsDelegates, hasLength(4));
  });

  test('表外语言取英文字典，不掉中文', () {
    // 荷兰语不在 14 语种表内：SDK 里应当是英文，而不是中文。
    final nl = AppStrings(const Locale('nl'));
    expect(nl.t('dock.text'), isNot('文字翻译'));
    expect(nl.t('dock.text'), AppStrings(const Locale('en')).t('dock.text'));
    // 字典里没有的 key 也要给出可读的东西，不能返回空串。
    expect(nl.t('__no_such_key__'), '__no_such_key__');
  });

  testWidgets('宿主是英文时，SDK 页面文案就是英文（不是在页面里另设一遍）', (tester) async {
    await pumpShell(
      tester,
      locale: ValueNotifier(const Locale('en')),
      page: const KunjingAiTextPage(),
    );
    await tester.pump();

    expect(find.text('Text Translation'), findsOneWidget);
    expect(find.text('文字翻译'), findsNothing);
  });

  testWidgets('宿主切语言 → 四个翻译屏的源语言跟着改', (tester) async {
    // 语义：界面是英文，进翻译页默认「英语 → 中文」，用户不用每屏再选一次。
    final locale = ValueNotifier(const Locale('zh'));
    final state = await pumpShell(tester, locale: locale);

    // 先手动改成日→英，模拟用户上次的选择。
    state.setLang('/s-text', src: 'ja', tgt: 'en');
    expect(state.langPair('/s-text').$1, 'ja');

    locale.value = const Locale('en');
    await tester.pumpAndSettle();

    final pair = state.langPair('/s-text');
    expect(pair.$1, 'en', reason: '界面语言变了，源语言要跟过去');
    expect(pair.$2, isNot('en'), reason: '撞车时目标语言换成另一种');

    // 语音两屏同样联动（听译 / 面对面）。
    expect(state.langPair('/s-listen').$1, 'en');
    expect(state.langPair('/s-face').$1, 'en');
  });
}

/// 客户自己的首页：一个入口按钮，没有 SDK 的任何东西。
class _CustomerHome extends StatelessWidget {
  const _CustomerHome();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () {},
          child: const Text('离线翻译'),
        ),
      ),
    );
  }
}
