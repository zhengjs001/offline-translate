import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/device_tier.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/system_tts.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_router.dart';

/// 语种 → 引擎路由回归（方案 B §2.1）。
///
/// 这批断言的意义：59 种语种必须被**完整**分成 1 + 31 + 27，一个不多一个不少。
/// 名单错了不会报错，只会表现成「选了某种语言，喇叭点了没反应」或者
/// 「路由到多语种包，但该包压根不覆盖这个语种，合成出乱码」。
void main() {
  group('ttsRouteFor', () {
    test('中文走中文引擎，含 zh-CN 这类带地区的写法', () {
      expect(ttsRouteFor('zh'), TtsRoute.zh);
      expect(ttsRouteFor('zh-CN'), TtsRoute.zh);
      expect(ttsRouteFor('zh-Hans'), TtsRoute.zh);
    });

    test('Supertonic 的 31 种全部走多语种包', () {
      expect(kSupertonicLangs.length, 31);
      for (final code in kSupertonicLangs) {
        expect(ttsRouteFor(code), TtsRoute.multi, reason: '$code 应走多语种');
      }
    });

    test('波斯语按不支持处理（MOSS int8 只声明 en/zh/ja）', () {
      // 模型卡宣称 20 种含 fa，但 int8 包 README 的 Known limitations 明写
      // "English / Chinese / Japanese only"。阶段 0 验证通过前不许当支持。
      expect(ttsRouteFor('fa'), TtsRoute.unsupported);
      expect(ttsRouteFor('fa-IR'), TtsRoute.unsupported);
    });

    test('未知 / 空语种码不静默降级成别的语言', () {
      expect(ttsRouteFor(null), TtsRoute.unsupported);
      expect(ttsRouteFor(''), TtsRoute.unsupported);
      expect(ttsRouteFor('xx'), TtsRoute.unsupported);
    });
  });

  group('resolveTtsRoute（叠加平台与已装发音人）', () {
    // 假原生：本机装着泰语/英语/中文发音人。
    const systtsChannel = MethodChannel('kunjingai/systts');
    void mockVoices(List<String> langs) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(systtsChannel, (call) async {
        if (call.method == 'voices') return langs;
        if (call.method == 'available') return true;
        return null;
      });
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(systtsChannel, null);
      SystemTts.debugReset();
      DeviceProbe.debugSetCachedRamMb(null);
    });

    test('首次判定：resolveTtsRouteAsync 先把清单探出来，th 才命中 system', () async {
      // 这条钉住 2026-12-10 真机反馈的那个 bug：「中文→泰语点喇叭不出声，
      // 弹『该语种暂不支持语音播报』」。现场是探测从未被执行 —— 它只写在
      // warmUp 的 `case TtsRoute.system:` 里，而能否进那个分支又取决于
      // 清单探没探过。th 端侧没模型，于是永远 unsupported。
      SystemTts.debugPlatformOverride = true;
      mockVoices(['th-TH', 'en-US', 'zh-CN']);
      expect(SystemTts.isProbed, isFalse);

      // 同步版此时只能「宁可少承诺」，这正是线上用户看到的现象。
      expect(resolveTtsRoute('th'), TtsRoute.unsupported,
          reason: '清单还没探，同步判定必须保守 —— 但要能自愈，见下一条');

      expect(await resolveTtsRouteAsync('th'), TtsRoute.system,
          reason: '异步版必须先 ensureProbed 再判，否则泰语永远没有出声路径');
      expect(SystemTts.canSpeak('th'), isTrue);
      // 探完是幂等的，第二句不该再跑通道。
      expect(await resolveTtsRouteAsync('th'), TtsRoute.system);
    });

    test('探测首次抛异常不禁用整台设备：下一次 ensureProbed 还能探到', () async {
      SystemTts.debugPlatformOverride = true;
      var boom = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(systtsChannel, (call) async {
        if (call.method != 'voices') return null;
        if (boom) throw PlatformException(code: 'boom');
        return ['th-TH'];
      });

      await SystemTts.ensureProbed();
      expect(SystemTts.isProbed, isFalse,
          reason: '一次通道抖动不该判死整台设备（置 probed 就再也不会重探）');

      boom = false;
      await SystemTts.ensureProbed();
      expect(SystemTts.canSpeak('th'), isTrue);
    });

    test('安卓：没有发音人通道，th / ms 一路判不支持', () {
      SystemTts.debugPlatformOverride = false;
      SystemTts.debugSetVoiceLangs({'th-th', 'ms-my'}); // 即使塞了也读不到
      expect(resolveTtsRoute('th'), TtsRoute.unsupported);
      expect(resolveTtsRoute('ms'), TtsRoute.unsupported);
      // 有模型的照旧走神经引擎
      expect(resolveTtsRoute('en'), TtsRoute.multi);
      expect(resolveTtsRoute('zh'), TtsRoute.zh);
    });

    test('iOS：装了发音人就第一层命中，连中文也不建神经会话', () {
      SystemTts.debugPlatformOverride = true;
      SystemTts.debugSetVoiceLangs({'th-th', 'ms-my', 'en-us', 'zh-cn'});
      // kIosPreferSystemVoice 决定这一层：它要是被改成 false，这里会全变回
      // multi / zh —— 那正是「音色优先」与「零内存优先」的分水岭。
      expect(resolveTtsRoute('th'), TtsRoute.system);
      expect(resolveTtsRoute('en'), TtsRoute.system);
      expect(resolveTtsRoute('zh'), TtsRoute.system);
      // 没发音人且没模型：tl / fa 依旧不支持
      expect(resolveTtsRoute('tl'), TtsRoute.unsupported);
      expect(resolveTtsRoute('fa'), TtsRoute.unsupported);
    });

    test('iOS：没装发音人就退回神经引擎，不假装能播', () {
      SystemTts.debugPlatformOverride = true;
      SystemTts.debugSetVoiceLangs({});
      expect(resolveTtsRoute('en'), TtsRoute.multi);
      expect(resolveTtsRoute('zh'), TtsRoute.zh);
      expect(resolveTtsRoute('th'), TtsRoute.unsupported);
    });

    test('发音人还没探测完时：不许命中 system 路由', () {
      SystemTts.debugPlatformOverride = true;
      // 不调用 debugSetVoiceLangs —— _probed 仍是 false
      expect(SystemTts.isProbed, isFalse);
      expect(resolveTtsRoute('en'), TtsRoute.multi);
      expect(resolveTtsRoute('th'), TtsRoute.unsupported);
    });

    test('安卓小内存机（< 5 GB）一条神经 TTS 都不给播', () {
      SystemTts.debugPlatformOverride = false;
      DeviceProbe.debugSetCachedRamMb(3800); // 标称 4 GB 机实测值
      expect(resolveTtsRoute('zh'), TtsRoute.unsupported);
      expect(resolveTtsRoute('en'), TtsRoute.unsupported);
      // 6 GB 机照旧
      DeviceProbe.debugSetCachedRamMb(5600);
      expect(resolveTtsRoute('en'), TtsRoute.multi);
    });

    test('探不到整机内存时放行（不能因为量不到就锁死功能）', () {
      SystemTts.debugPlatformOverride = false;
      DeviceProbe.debugSetCachedRamMb(null);
      expect(resolveTtsRoute('en'), TtsRoute.multi);
    });
  });

  group('与 App 语种表对账', () {
    test('59 种 = 中文 1 + 多语种 31 + 不支持 27', () {
      final codes = Languages.fallback.map((l) => l.code).toList();
      expect(codes.length, 59);

      final zh = codes.where((c) => ttsRouteFor(c) == TtsRoute.zh).toList();
      final multi = codes.where((c) => ttsRouteFor(c) == TtsRoute.multi).toList();
      final none = codes.where((c) => ttsRouteFor(c) == TtsRoute.unsupported).toList();

      expect(zh, ['zh']);
      expect(multi.length, 31, reason: '多语种覆盖数必须与 Supertonic 模型卡一致');
      expect(none.length, 27);
      expect(zh.length + multi.length + none.length, codes.length,
          reason: '三种路由必须覆盖全部语种，不能漏');
    });

    test('多语种名单里没有 App 语种表之外的语言', () {
      final known = Languages.fallback.map((l) => l.code).toSet();
      final extra = kSupertonicLangs.difference(known);
      expect(extra, isEmpty, reason: '路由到 $extra 也选不出来，属于死配置');
    });
  });

  group('AppState.requiredForLang', () {
    late AppState state;
    setUp(() => state = AppState());
    tearDown(() => state.dispose());

    test('中文与其余可播语种都只依赖同一个合包', () {
      // 合包后 `requiredForLang` 返回的是 **UI id**（`tts`）而不是包 id：
      // `_pkgs` 的键来自 buildUiIdMap，那里只留 `tts` 一个。
      expect(state.requiredForLang('zh'), {'tts'});
      expect(state.requiredForLang('en'), {'tts'});
      expect(state.requiredForLang('de'), {'tts'});
    });

    test('不支持的语种返回空集，且空集不得被当成「可以播」', () {
      expect(state.requiredForLang('th'), isEmpty);
      // 空集最容易在调用方被写成 `if (need.isEmpty) return true` —— 那就反了。
      expect(state.canSpeakLang('th'), isFalse);
    });

    test('包没装好时判为不可播，并指出缺哪个包', () {
      // 初始态所有包都是 idle：中文包与多语种包都不算就绪。
      expect(state.canSpeakLang('zh'), isFalse);
      expect(state.missingPkgForLang('zh'), 'tts');
      expect(state.missingPkgForLang('en'), 'tts');
    });

    test('不支持的语种不该报「缺包」，否则会误导用户去下载', () {
      expect(state.missingPkgForLang('th'), isNull);
      expect(state.missingPkgForLang('fa'), isNull);
    });
  });
}
