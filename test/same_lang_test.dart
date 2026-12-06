import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';

/// 源 / 目标语种撞车的处理口径：
///
/// **不提示、不拒绝**，而是把「用户没改动的那一侧」静默换成默认语言
/// （改源 → 目标给 English；改目标 → 源给中文）。四个翻译页共用
/// [AppState.setLang] 这一处逻辑。
void main() {
  Future<void> pumpReady(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
  }

  Future<void> pickFromBar(WidgetTester tester, String barText, String picked) async {
    await tester.tap(
      find.descendant(of: find.byType(LangBar), matching: find.text(barText)).last,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(picked).last);
    await tester.pumpAndSettle();
  }

  /// 任何页面都不该再出现这条提示。
  void expectNoSameLangToast() {
    expect(
      find.text('原文和译文语言不能相同'),
      findsNothing,
      reason: '撞车应静默纠正，不再弹提示',
    );
  }

  test('改源语言撞车：目标自动落到默认语言', () {
    final state = AppState();
    addTearDown(state.dispose);
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'en');
    // 把源也选成 English → 与目标相同
    state.setLang(AppRoutes.text, src: 'en');
    expect(state.langPair(AppRoutes.text), ('en', 'zh'), reason: '源变 en 后目标应换成中文');
  });

  test('改目标语言撞车：源自动落到默认语言', () {
    final state = AppState();
    addTearDown(state.dispose);
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'en');
    // 把目标选成中文 → 与源相同
    state.setLang(AppRoutes.text, tgt: 'zh');
    expect(state.langPair(AppRoutes.text), ('en', 'zh'), reason: '目标变中文后源应换成英文');
  });

  test('四个翻译页共用同一套纠正逻辑，永远不会出现源 = 目标', () {
    final state = AppState();
    addTearDown(state.dispose);
    for (final route in [
      AppRoutes.text,
      AppRoutes.camera,
      AppRoutes.listen,
      AppRoutes.face,
    ]) {
      state.setLang(route, src: 'ja', tgt: 'en');
      state.setLang(route, tgt: 'ja'); // 改目标撞车 → 源被换掉
      final p = state.langPair(route);
      expect(p.$1, isNot(p.$2), reason: '$route 不应出现源 = 目标');
      expect(p.$1, 'en', reason: '$route 撞车后源应落到默认 English');
      expect(p.$2, 'ja', reason: '$route 用户刚选的目标语言要保留');
    }
  });

  testWidgets('文字翻译：目标选成与源相同，自动换源且不提示', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await pickFromBar(tester, 'English', '中文');

    expect(state.langPair(AppRoutes.text), ('en', 'zh'), reason: '目标变中文后源应换成英文');
    expectNoSameLangToast();
  });

  testWidgets('拍照翻译：目标选成与源相同，自动换源且不提示', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.camera, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    await pickFromBar(tester, 'English', '中文');

    expect(state.langPair(AppRoutes.camera), ('en', 'zh'), reason: '目标变中文后源应换成英文');
    expectNoSameLangToast();
  });

  testWidgets('同声听译：目标选成与源相同，自动换源且不提示', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.listen, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.listen);

    await pickFromBar(tester, 'English', '中文');

    expect(state.langPair(AppRoutes.listen), ('en', 'zh'));
    expectNoSameLangToast();
  });

  testWidgets('面对面：目标选成与源相同，自动换源且不提示', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.face, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.face);

    await pickFromBar(tester, 'English', '中文');

    expect(state.langPair(AppRoutes.face), ('en', 'zh'));
    expectNoSameLangToast();
  });

  test('swapLangs：四个路由都能对调，两次对调回到原样', () {
    final state = AppState();
    addTearDown(state.dispose);
    for (final route in [
      AppRoutes.text,
      AppRoutes.camera,
      AppRoutes.listen,
      AppRoutes.face,
    ]) {
      state.setLang(route, src: 'ja', tgt: 'en');
      state.swapLangs(route);
      expect(state.langPair(route), ('en', 'ja'), reason: '$route 没对调');
      state.swapLangs(route);
      expect(state.langPair(route), ('ja', 'en'), reason: '$route 对调两次应回到原样');
    }
  });

  testWidgets('语种栏单箭头也能点：点一下源 / 目标对调', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    final arrow = find.byWidgetPredicate(
      (w) => w is ProtoIconWidget && w.name == 'arrowR',
    );
    expect(arrow, findsOneWidget, reason: '单向页仍是单箭头，不该换成双向 ⇄');

    await tester.tap(arrow);
    await tester.pumpAndSettle();

    expect(state.langPair(AppRoutes.text), ('en', 'zh'), reason: '点箭头应对调');
    expect(arrow, findsOneWidget, reason: '对调只换语言，箭头形状不变');
    expect(
      tester.getCenter(find.text('English')).dx <
          tester.getCenter(find.text('中文')).dx,
      isTrue,
      reason: 'English 应换到左边显示',
    );
  });

  testWidgets('箭头的热区比图标大：点偏 18px 仍能对调', (tester) async {
    final state = AppState()..prepareReady();
    state.setLang(AppRoutes.text, src: 'zh', tgt: 'en');
    await pumpReady(tester, state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    final arrow = find.byWidgetPredicate(
      (w) => w is ProtoIconWidget && w.name == 'arrowR',
    );
    // 图标只有 20px，正中心往右 18px 已在图标外，但还在 44 宽热区内。
    await tester.tapAt(tester.getCenter(arrow) + const Offset(18, 0));
    await tester.pumpAndSettle();

    expect(
      state.langPair(AppRoutes.text),
      ('en', 'zh'),
      reason: '热区要是只有 20px，这一下就点空了 —— 手指根本点不中',
    );
  });
}

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}
