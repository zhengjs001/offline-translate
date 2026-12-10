import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 系统发音人（iOS `AVSpeechSynthesizer` / 安卓 `TextToSpeech`）的 Dart 侧门面。
///
/// 用途有两个：
/// - **没有神经语音的语种**（28 种语音语种里的 th / ms）在 iOS 上用它朗读；
/// - **神经网络 TTS 放不下内存时**的兜底。跑在系统进程里，对本进程零内存
///   成本，代价是音色与韵律差一档。
///
/// 通道 `kunjingai/systts`：
/// - `available` → bool（通道是否存在）
/// - `voices` → `List<String>`（**本机已安装**的发音人语言码）
/// - `speak {text, lang, rate}` → int：>0 本次播报代号；-1 = 没有该语种发音人；0 = 没播起来
/// - `stop` → nil
/// - 原生 → Dart：`onDone {gen, cancelled}`，播完或被打断时回调
///
/// **安卓侧暂未实现**：通道在安卓上抛 `MissingPluginException`，
/// [platformSupported] 直接判 false，调用方按「只显示文字」回落 —— 与加这个
/// 通道之前的行为完全一致，不会引入新问题。真要做也得先确认各家 ROM 自带
/// TTS 引擎的语种覆盖（国产 ROM 常见只有中英），否则界面标签同样会撒谎。
class SystemTts {
  static const _ch = MethodChannel('kunjingai/systts');

  /// 原生「拿不到该语种发音人」的返回码，与 `SystemTts.swift` 里的 `-1` 对齐。
  static const int noVoice = -1;

  /// 一次性探测结果。通道不存在（桌面 / 安卓 / 单测）时永久置 false，
  /// 免得每句播报都白跑一次通道往返（约 1 ms，但在每句的路径上）。
  static bool _unsupported = false;
  static bool _hooked = false;
  static void Function()? _onDone;

  /// 本机已安装的发音人语言码（小写 BCP-47 全码，如 `th-th` / `zh-cn`）。
  static Set<String> _voiceLangs = const <String>{};
  static bool _probed = false;
  static Future<Set<String>>? _probing;

  /// 单测 / 预览用：强制假定平台，绕过 `defaultTargetPlatform`。
  @visibleForTesting
  static bool? debugPlatformOverride;

  /// 这个平台能不能走系统发音人。**只有 iOS**：安卓通道没实现。
  ///
  /// 用 [defaultTargetPlatform] 而不是 `dart:io` 的 `Platform`：后者在 web
  /// 上编译期就不存在，而这个 SDK 需要能编到 web 预览。
  static bool get platformSupported =>
      debugPlatformOverride ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);

  /// 探测跑完了没有。**没跑完时调用方一律按「不支持」处理** —— 宁可少承诺，
  /// 也不能先贴一个「iOS 系统发音」的标签，再被用户点出一片静音。
  static bool get isProbed => _probed;

  static Set<String> get cachedVoiceLangs => _voiceLangs;

  @visibleForTesting
  static void debugSetVoiceLangs(Set<String>? langs) {
    _probed = true;
    _voiceLangs = {for (final l in langs ?? const <String>[]) l.toLowerCase()};
  }

  @visibleForTesting
  static void debugReset() {
    _unsupported = false;
    _probed = false;
    _voiceLangs = const <String>{};
    _probing = null;
    debugPlatformOverride = null;
  }

  static Future<bool> isAvailable() async {
    if (_unsupported) return false;
    if (!platformSupported) return false;
    try {
      final ok = await _ch.invokeMethod<bool>('available');
      _hook();
      if (ok != true) _unsupported = true;
      return ok == true;
    } on MissingPluginException {
      // 通道根本不存在（安卓 / 桌面 / 通道没注册）：这才是「永久没有」。
      _unsupported = true;
      return false;
    } catch (_) {
      // **偶发异常不要永久否定**：可能是通道还没就绪的时序问题，下次再问一次
      // 就好。一次抖动就 latch 成 false，等于整台设备永久「没有系统发音人」，
      // 用户点喇叭只会看到「该语种暂不支持语音播报」。
      return false;
    }
  }

  /// 本机装有哪些语言的发音人。结果缓存；[refresh] 用于用户去系统设置装完
  /// 发音人回来时重新取一次（一次通道往返，<1 ms）。
  ///
  /// 并发调用共用同一个 Future：App 启动预热一次，语言列表弹层打开时可能
  /// 再问一次，不该跑两遍通道。
  static Future<Set<String>> voiceLangs({bool refresh = false}) {
    if (!refresh && _probed) return Future.value(_voiceLangs);
    final pending = _probing;
    if (!refresh && pending != null) return pending;
    final f = _probe();
    _probing = f;
    return f;
  }

  static Future<Set<String>> _probe() async {
    if (_unsupported || !platformSupported) {
      _probed = true;
      return _voiceLangs;
    }
    try {
      final list = await _ch.invokeListMethod<String>('voices') ?? const <String>[];
      _voiceLangs = {for (final l in list) l.toLowerCase()};
      _probed = true;
      _hook();
    } on MissingPluginException {
      _unsupported = true;
      _probed = true;
    } catch (_) {
      // 通道偶发异常**不能置 [_probed]**：置了就再也不会重探，一次抖动 =
      // 这台设备永久判「没发音人」。留在未探测状态，下一次 [ensureProbed]
      // 或 refresh 还能再试。
    } finally {
      _probing = null;
    }
    return _voiceLangs;
  }

  /// 确保发音人清单**至少探过一次**（幂等，<1 ms，安卓 / 已探过直接返回）。
  ///
  /// **为什么必须有这个入口**：`resolveTtsRoute` 是同步函数，而第一层判定
  /// 「本机有发音人吗」只能读缓存。缓存没探过时 [canSpeak] 一律 false，于是
  /// `th` / `ms` 这类**端侧没有模型**的语种会一路走到 `unsupported` ——
  /// 用户点喇叭看到的就是「该语种暂不支持语音播报」（实际是支持的）。
  ///
  /// 这个死循环曾经真的存在：探测只写在 `warmUp` 的 `case TtsRoute.system:`
  /// 分支里，而能不能进那个分支又取决于清单探没探过 → 生产环境里
  /// `voiceLangs()` 一次都没跑过，整套系统发音人形同不存在。
  static Future<void> ensureProbed() async {
    if (_probed) return;
    if (!platformSupported || _unsupported) {
      _probed = true;
      return;
    }
    await voiceLangs();
  }

  /// 这台设备现在能不能用系统发音人念 [lang]。
  ///
  /// 读 [voiceLangs] 的缓存，**同步**判定：`canSpeakLang` 一类的门控在构建期
  /// 调用，不能 await。缓存空就等于不能。
  static bool canSpeak(String? lang) {
    if (lang == null || lang.isEmpty) return false;
    if (!platformSupported || !_probed) return false;
    final l = lang.toLowerCase();
    if (_voiceLangs.contains(l)) return true;
    // `zh` / `zh-CN` / `zh-Hans` 都要能命中已装的 `zh-cn`。
    final base = l.split('-').first;
    for (final v in _voiceLangs) {
      if (v == base || v.startsWith('$base-')) return true;
    }
    return false;
  }

  /// 原生回报「播完了」。同一时刻只有一个播报，所以回调不需要排队。
  static void onDone(void Function() cb) {
    _onDone = cb;
    _hook();
  }

  static void _hook() {
    if (_hooked) return;
    _hooked = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'onDone') _onDone?.call();
      return null;
    });
  }

  /// 开始播报。返回值就是原生代号：
  /// - `> 0`：播起来了，`onDone` 会带回同一个号；
  /// - [noVoice]：该语种在这台设备上没有发音人（用户只能读文字）；
  /// - `0`：通道异常 / 参数无效，没播起来。
  ///
  /// [rate] 是 0~1 的抽象语速（iOS 默认 0.5），不是字/分钟。
  static Future<int> speak(String text, {required String lang, double rate = 0.5}) async {
    if (text.trim().isEmpty) return 0;
    try {
      final id = await _ch.invokeMethod<int>('speak', {
        'text': text,
        'lang': lang,
        'rate': rate,
      });
      return id ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> stop() async {
    try {
      await _ch.invokeMethod<void>('stop');
    } catch (_) {
      // 停不下来不该反过来影响调用方（它接下来还要播下一句）。
    }
  }

  /// 估算这段文本念完要多久，只用于**兜底定时器**：原生 `onDone` 正常会到，
  /// 但打断 / 通道异常时可能丢，丢了气泡就会一直转圈。
  ///
  /// 系数取自实测（系统发音人默认语速）：中文约 4.4 字/秒、英文约 15 字符/秒。
  /// 宁可估长一点 —— 估短了会在还在念的时候把状态清掉。
  static int estimateMs(String text, String lang) {
    final cjk = RegExp(r'[\u4e00-\u9fff]').allMatches(text).length;
    final isCjk = lang.toLowerCase().startsWith('zh') || cjk * 2 > text.length;
    final ms = isCjk ? (text.length / 4.4 * 1000) : (text.length / 15 * 1000);
    return ms.round().clamp(600, 30000);
  }
}
