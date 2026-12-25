import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';
import 'package:kunjingai_offline_translate/src/core/speak_action.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/system_tts.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_router.dart';

/// 26+2 语音场景语种收窄：
/// 选择器只有 28 种（26 能出声 + 2 仅文字），旧存档里的表外语种读到就纠正，
/// 2 种仅文字不进合成引擎、不静默。
///
/// 2026-12-10 从 24+4 改成 26+2：`th` / `ms` 在 iOS 上走系统发音人，能出声了；
/// 但它们在**安卓**上仍然没有路径，所以「能不能播」必须按平台判
/// （[resolveTtsRoute]），不能只看 [Languages.voiceTextOnly] 这张静态表。
void main() {
  group('语种集合', () {
    test('语音场景 28 种，等于 26 能出声 + 2 仅文字', () {
      expect(Languages.voiceCodes.length, 28);
      expect(Languages.voiceCodes.length - Languages.voiceTextOnly.length, 26);
      expect(Languages.voiceAvailable().length, 28);
      expect(
        Languages.voiceAvailable().every((l) => Languages.voiceCodes.contains(l.code)),
        isTrue,
      );
    });

    test('2 种仅文字恰好是 tl/fa，且都在 28 种内', () {
      expect(Languages.voiceTextOnly, {'tl', 'fa'});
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
    test('canSpeakLang：2 种仅文字 = false；其余 26 种里安卓只有 24 种能播', () {
      for (final c in Languages.voiceTextOnly) {
        expect(canSpeakLang(c), isFalse, reason: '$c 应仅文字');
      }
      // th / ms 走 iOS 系统发音人：`flutter test` 跑在安卓口径下（没有发音人
      // 通道），所以这里必须是 false —— 它们**不是**静态的「仅文字」，
      // 在 iOS 上会变成 true，见下面那条用例。
      expect(canSpeakLang('th'), isFalse);
      expect(canSpeakLang('ms'), isFalse);
      final full = Languages.voiceCodes
          .difference(Languages.voiceTextOnly)
          .difference({'th', 'ms'});
      for (final c in full) {
        expect(canSpeakLang(c), isTrue, reason: '$c 应可播报');
      }
    });

    test('th / ms 在装了发音人的 iOS 上可播（不是静态仅文字）', () {
      SystemTts.debugPlatformOverride = true;
      SystemTts.debugSetVoiceLangs({'th-th', 'ms-my', 'en-us', 'zh-cn'});
      addTearDown(SystemTts.debugReset);
      expect(canSpeakLang('th'), isTrue);
      expect(canSpeakLang('ms'), isTrue);
      expect(resolveTtsRoute('th'), TtsRoute.system);
      // tl 既没模型也没发音人：装了什么都不能播。
      expect(canSpeakLang('tl'), isFalse);
      expect(resolveTtsRoute('tl'), TtsRoute.unsupported);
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

    test('仅文字 2 种在 TTS 纯路由里都是 unsupported', () {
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

    test('仅文字 2 种（tl/fa）仍是合法的听译语种，不被纠正', () async {
      final s = await stateWith(
        '{"${AppRoutes.listen}":{"s":"tl","t":"en"}}',
      );
      addTearDown(s.dispose);
      expect(s.langPair(AppRoutes.listen), ('tl', 'en'));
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

    testWidgets('听译页语种弹窗：总共 28 种语言，只有 2 种标「仅文字」', (tester) async {
      final state = AppState()..prepareReady();
      // 不手动 dispose：OfflineTranslateApp 卸载时会 dispose 同一个 state。
      await pumpPhone(tester, state);

      await tester.tap(find.text('同传听译').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文').first);
      await tester.pumpAndSettle();

      expect(find.text('选择源语言'), findsOneWidget);
      expect(find.text('总共 28 种语言'), findsOneWidget);

      // 菲律宾语（tl）没模型、iOS 也没发音人：仍然是「仅文字」。
      await tester.enterText(find.byType(TextField).first, '菲律宾');
      await tester.pumpAndSettle();
      expect(find.text('菲律宾语'), findsOneWidget);
      expect(find.text('仅文字'), findsOneWidget);

      // 泰语（th）现在在 iOS 上能念，**不再**挂「仅文字」—— 挂了就是撒谎。
      // 搜「泰」而不是「泰语」：搜索框自己的文字也会被 find.text 命中。
      await tester.enterText(find.byType(TextField).first, '泰');
      await tester.pumpAndSettle();
      expect(find.text('泰语'), findsOneWidget);
      expect(find.text('仅文字'), findsNothing);

      // 表外语种（保加利亚语 bg）在语音场景搜不到。
      await tester.enterText(find.byType(TextField).first, '保加利');
      await tester.pumpAndSettle();
      expect(find.text('未找到匹配的语言'), findsOneWidget);
    });

    testWidgets('文字页语种弹窗按 Qwen3 全量计数，无「仅文字」角标', (tester) async {
      final state = AppState()..prepareReady();
      // 不手动 dispose：OfflineTranslateApp 卸载时会 dispose 同一个 state。
      await pumpPhone(tester, state);

      await tester.tap(find.text('文字翻译').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文').first);
      await tester.pumpAndSettle();

      expect(find.text('总共 ${Languages.forEngine("qwen3").length} 种语言'), findsOneWidget);
      expect(find.text('仅文字'), findsNothing);
    });
  });
}
