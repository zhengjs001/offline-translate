import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';
import 'package:kunjingai_offline_translate/src/core/speak_action.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_router.dart';

/// 24+4 语音场景语种收窄：
/// 选择器只有 28 种（24 全语音 + 4 仅文字），旧存档里的表外语种读到就纠正，
/// 4 种仅文字不进合成引擎、不静默。
void main() {
  group('语种集合', () {
    test('语音场景 28 种，等于 24 全语音 + 4 仅文字', () {
      expect(Languages.voiceCodes.length, 28);
      expect(Languages.voiceCodes.length - Languages.voiceTextOnly.length, 24);
      expect(Languages.voiceAvailable().length, 28);
      expect(
        Languages.voiceAvailable().every((l) => Languages.voiceCodes.contains(l.code)),
        isTrue,
      );
    });

    test('4 种仅文字恰好是 th/ms/tl/fa，且都在 28 种内', () {
      expect(Languages.voiceTextOnly, {'th', 'ms', 'tl', 'fa'});
      for (final c in Languages.voiceTextOnly) {
        expect(Languages.voiceCodes.contains(c), isTrue, reason: '$c 应在语音池内');
      }
    });

    test('前 8 条仍按 ttsFirst 顺序置顶', () {
      expect(
        Languages.voiceAvailable().take(8).map((l) => l.code).toList(),
        Languages.ttsFirst,
      );
    });
  });

  group('播报能力', () {
    test('canSpeakLang：4 种仅文字 = false，24 种全语音 = true', () {
      for (final c in Languages.voiceTextOnly) {
        expect(canSpeakLang(c), isFalse, reason: '$c 应仅文字');
      }
      final full = Languages.voiceCodes.difference(Languages.voiceTextOnly);
      for (final c in full) {
        expect(canSpeakLang(c), isTrue, reason: '$c 应可播报');
      }
    });

    test('canSpeakLang：带地区写法归一、空值兜底', () {
      // canSpeakLang 只判「能不能合成」，bg 有引擎所以是 true；
      // 它不在 28 种选择器池里是另一件事（由 voiceCodes 控制）。
      expect(canSpeakLang('bg'), isTrue);
      expect(canSpeakLang('zh-CN'), isTrue);
      expect(canSpeakLang('TH'), isFalse);
      expect(canSpeakLang(null), isFalse);
      expect(canSpeakLang(''), isFalse);
    });

    test('能念但不在 28 种池里的 8 种，选择器不给选', () {
      const textOnlyButSpeakable = {'bg', 'uk', 'sk', 'sl', 'hr', 'lt', 'lv', 'et'};
      for (final c in textOnlyButSpeakable) {
        expect(Languages.voiceCodes.contains(c), isFalse, reason: '$c 不在语音选择器内');
        expect(canSpeakLang(c), isTrue, reason: '$c 仍有合成引擎');
      }
    });

    test('仅文字 4 种在 TTS 路由里都是 unsupported', () {
      for (final c in Languages.voiceTextOnly) {
        expect(ttsRouteFor(c), TtsRoute.unsupported, reason: '$c 无合成引擎');
      }
    });
  });

  group('历史存档纠正', () {
    Future<AppState> stateWith(String pairJson) async {
      final s = AppState();
      await s.bindStore(MemoryStore({'ui.langPairs': pairJson}));
      return s;
    }

    test('听译页表外源语被纠正为默认中文，目标保留合法值', () async {
      final s = await stateWith(
        '{"${AppRoutes.listen}":{"s":"bg","t":"en"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.listen), ('zh', 'en'));
    });

    test('面对面目标语是表外语种，纠正为默认英文', () async {
      final s = await stateWith(
        '{"${AppRoutes.face}":{"s":"zh","t":"uk"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.face), ('zh', 'en'));
    });

    test('仅文字 4 种是合法的，不被纠正', () async {
      final s = await stateWith(
        '{"${AppRoutes.listen}":{"s":"th","t":"en"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.listen), ('th', 'en'));
    });

    test('带地区写法的合法语种归一后不被误杀', () async {
      final s = await stateWith(
        '{"${AppRoutes.listen}":{"s":"zh-CN","t":"en"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.listen), ('zh-CN', 'en'));
    });

    test('文字/拍照页仍允许 59 种全部语种，不受语音池限制', () async {
      final s = await stateWith(
        '{"${AppRoutes.text}":{"s":"bg","t":"uk"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.text), ('bg', 'uk'));
    });

    test('两侧都表外时分别纠正，且不会撞成同一种', () async {
      final s = await stateWith(
        '{"${AppRoutes.face}":{"s":"bg","t":"uk"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.face), ('zh', 'en'));
    });
  });

  group('选择器 UI', () {
    Future<void> pumpPhone(WidgetTester tester, AppState state) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
      await tester.pump();
    }

    testWidgets('听译页语种弹窗：共 28 种，4 种标「仅文字」', (tester) async {
      final state = AppState()..prepareReady();
      // 不手动 dispose：OfflineTranslateApp 卸载时会 dispose 同一个 state。
      await pumpPhone(tester, state);

      await tester.tap(find.text('同声听译').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文').first);
      await tester.pumpAndSettle();

      expect(find.text('选择源语言'), findsOneWidget);
      expect(find.text('共 28 种'), findsOneWidget);

      // 列表懒加载，搜出「仅文字」的语种再看角标。
      await tester.enterText(find.byType(TextField).first, '泰');
      await tester.pumpAndSettle();
      expect(find.text('泰语'), findsOneWidget);
      expect(find.text('仅文字'), findsOneWidget);

      // 表外语种（保加利亚语 bg）在语音场景搜不到。
      await tester.enterText(find.byType(TextField).first, '保加利');
      await tester.pumpAndSettle();
      expect(find.text('未找到匹配的语言'), findsOneWidget);
    });

    testWidgets('文字页语种弹窗仍是 59 种，无「仅文字」角标', (tester) async {
      final state = AppState()..prepareReady();
      // 不手动 dispose：OfflineTranslateApp 卸载时会 dispose 同一个 state。
      await pumpPhone(tester, state);

      await tester.tap(find.text('文字翻译').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文').first);
      await tester.pumpAndSettle();

      expect(find.text('共 ${Languages.available().length} 种'), findsOneWidget);
      expect(find.text('仅文字'), findsNothing);
    });
  });
}
