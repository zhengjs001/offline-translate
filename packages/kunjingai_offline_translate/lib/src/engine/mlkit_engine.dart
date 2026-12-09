import 'dart:async';
import 'dart:io';
import 'dart:math' show Point;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:google_mlkit_translation/google_mlkit_translation.dart';
import 'package:path_provider/path_provider.dart';

import '../core/languages.dart';
import 'translator_engine.dart';

/// 应用语种码 → ML Kit 翻译语种（BCP-47）。
/// 返回 null 表示该语种不在 ML Kit 支持清单内（03 §8.1：引导下载 Qwen 整包或提示不支持离线）。
TranslateLanguage? mlkitLanguageOf(String code) {
  final c = code.toLowerCase();
  final normalized = switch (c) {
    'zh-cn' || 'zh-hans' || 'zh-tw' || 'zh-hant' || 'zh-hk' => 'zh',
    'pt-br' => 'pt',
    'fil' => 'tl',
    _ => c.split('-').first,
  };
  for (final lang in TranslateLanguage.values) {
    if (lang.bcpCode == normalized) return lang;
  }
  return null;
}

/// 流量采样点。
///
/// 时间基准用单调时钟（`Stopwatch`）而不是墙上时间：模型下载可能跑十分钟，
/// 期间用户改系统时间、跨时区、自动校时都会让 `DateTime.now()` 跳变，
/// 一跳就会把「滚动窗口内增量」算错 —— 要么误判卡死，要么把窗口撑成负数。
class _RxSample {
  final Duration at;
  final int rx;
  const _RxSample(this.at, this.rx);
}

/// 基于 Google ML Kit 的离线翻译实现（W7 管线 A）。
///
/// - 懒加载：首次 translate 才创建 [OnDeviceTranslator]。
/// - 语种切换即释放旧实例，避免多 Translator 常驻。
/// - 无 GMS / 通道不可用 → [TranslateFailure.engineUnavailable]，由 UI 提示暂不支持离线。
class MlkitTranslatorEngine with MtEngineMeta implements TranslatorEngine {
  /// 引擎标识：资源页/语言表按它取 59 种语种。
  @override
  String get id => 'mlkit';

  /// ML Kit 全量 59 种（Qwen3 是 119 种，两者是部分重叠，不是超集）。
  @override
  Set<String>? get supportedLangs =>
      Languages.available().map((l) => l.code).toSet();

  /// 单次下载的**总时长上限**，不是「超时就失败」的判据。
  ///
  /// 0.1.0 时这里是 180s 固定 deadline，实测有两个方向的错：
  ///   - 慢网（3G / 弱信号）下 90s 才下 40%，180s 一到就被判失败，
  ///     可它明明还在动，再给两分钟就完事了；
  ///   - 网络直接不通时也要干等满 180s，界面毫无反馈。
  ///
  /// 现在改成「滚动续期」：只要滚动窗口内还有数据进来就继续等，
  /// 真正的失败判定交给 [stallWindow]（不动了）和这里（动得太久）。
  /// 10 分钟足够 30MB 的包在 50KB/s 下跑完，又不会让异常场景无限挂着。
  static Duration downloadTimeout = const Duration(minutes: 10);

  /// 首次探测窗口：触发下载后观察这么久，若设备几乎没有数据流入，
  /// 判定「网络到不了模型 CDN」立刻返回，而不是等满 [downloadTimeout]。
  ///
  /// 从 18s 收到 12s：18s 的窗口对「点一下就没反应」的体验来说太长，
  /// 而且实测拿不到包时 12s 内增量已经在 6KB 量级，够判了。
  static Duration trafficProbeWindow = const Duration(seconds: 12);

  /// 首次探测窗口内的最小流量阈值（字节）。
  ///
  /// 从 120KB 降到 60KB：30MB 的包只要 5KB/s 就能过这道坎。阈值定太高会把
  /// 弱网误判成「网络不通」——那个方向的错误比漏判更伤（用户被告知换网，
  /// 换了也没用，因为本来就在下）。
  static int trafficProbeThreshold = 60 * 1024;

  /// 卡死判定窗口：这段时间内增量低于 [stallThreshold] 就认为下载已经停住。
  ///
  /// 这是新增判据。原来的实现只判「一次流量」和「总超时」，中间那段
  /// 「下了一半然后断流」完全没覆盖 —— 用户会看着进度条不动，一直等到
  /// 180s 才被告知失败。
  static Duration stallWindow = const Duration(seconds: 30);

  /// 卡死窗口内的最小增量（字节）。30s 涨不到 10KB，基本可以判定断了。
  static int stallThreshold = 10 * 1024;

  /// 采样间隔。原实现 500ms 只用来查「落盘没有」，顺带采一次流量即可，
  /// 不必额外加压：2s 一次的流量表读数对 GMS 零影响。
  static Duration sampleInterval = const Duration(seconds: 2);

  /// 下载前的最低可用空间。语种包约 30MB，留 200MB 余量给 GMS 的解压与缓存。
  static int minFreeBytes = 200 * 1024 * 1024;

  OnDeviceTranslator? _translator;
  String? _pairKey;
  bool? _available;
  EngineUnavailableReason? _unavailable;

  /// 原生系统能力通道（见 android/.../MainActivity.kt）。
  static const _system = MethodChannel('kunjingai/system');

  /// 是否装了 GMS（三态：true / false / null=通道不可用）。
  ///
  /// 这一层不能省：ML Kit 的 ModelManager 在无 GMS 机型上**不抛异常**，
  /// `isModelDownloaded` 只返回 false，Dart 侧无法据此判定引擎不可用；
  /// 真等到 translateText 才挂死，只能落到超时分支，提示成「设备性能不足」。
  Future<bool?> _probeGms() async {
    try {
      return await _system
          .invokeMethod<bool>('hasGms')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// 可用性探测：先看 GMS，再看 ModelManager 是否能正常应答。
  ///
  /// 加超时兜底：个别 ROM 上通道可能长时间无响应，此时按不可用处理，
  /// 避免「翻译中…」永久卡住（按钮状态依赖本方法返回）。
  ///
  /// 同时记录**不可用的原因**：无 GMS 与 GMS 不应答要给出不同的处置建议。
  @override
  Future<bool> isAvailable() async {
    if (_available != null) return _available!;
    if (await _probeGms() == false) {
      _unavailable = EngineUnavailableReason.noGms;
      _available = false;
      return false;
    }
    try {
      final manager = OnDeviceTranslatorModelManager();
      // 任意一次探测调用；无 GMS 时抛 PlatformException / MissingPluginException。
      await manager
          .isModelDownloaded(TranslateLanguage.english.bcpCode)
          .timeout(const Duration(seconds: 5));
      _available = true;
    } catch (_) {
      // 有 GMS 但调不通：被厂商精简、版本过老、或服务被禁用。
      _unavailable = EngineUnavailableReason.gmsUnresponsive;
      _available = false;
    }
    return _available!;
  }

  /// 清掉可用性缓存，让下一次调用重新探测。
  ///
  /// 用途：用户在系统里更新 / 启用了 Google Play 服务后回到 App，
  /// 不该还拿着「不可用」的旧结论把语种列表全锁死。
  void invalidateAvailability() {
    _available = null;
    _unavailable = null;
  }

  /// 不可用的具体原因（无 GMS / GMS 不应答）。
  ///
  /// 刻意**不放进 `TranslatorEngine` 接口**：那会让所有实现（测试假引擎、
  /// 二期的自托管引擎）被迫实现一个跟它们无关的成员。只有 ML Kit 这一支
  /// 需要区分这两种失败，所以在具体类上暴露，由 UI 按类型取用。
  EngineUnavailableReason? get blockReason => _unavailable;

  @override
  Future<bool> isModelDownloaded(String targetLang) async {
    final lang = mlkitLanguageOf(targetLang);
    if (lang == null) return false;
    try {
      final manager = OnDeviceTranslatorModelManager();
      return await manager.isModelDownloaded(lang.bcpCode);
    } catch (_) {
      return false;
    }
  }

  /// 采设备累计接收字节；拿不到返回 -1（调用方据此放弃流量判据）。
  ///
  /// 两条通道，任一成功即可：
  ///   1. 原生 `TrafficStats.getTotalRxBytes()` —— 口径最准，但部分 ROM 返回
  ///      `TrafficStats.UNSUPPORTED`（-1），实测 PCHM00/Android 9 上就踩到了，
  ///      单靠它会让判据静默失效；
  ///   2. 退回读 `/proc/net/dev` 累加各网卡 rx 列 —— 无需权限，Android 9 可读。
  ///
  /// 用全设备流量而非本进程 UID：模型下载由 GMS / DownloadProvider 发起，
  /// 不记在 App 的 UID 上。
  Future<int> _rxBytes() async {
    try {
      final v = await _system
          .invokeMethod<int>('rxBytes')
          .timeout(const Duration(seconds: 2));
      if (v != null && v >= 0) return v;
    } catch (_) {}
    try {
      final s = await File('/proc/net/dev').readAsString();
      var total = 0;
      for (final line in s.split('\n')) {
        final i = line.indexOf(':');
        if (i < 0) continue;
        final cols = line.substring(i + 1).trim().split(RegExp(r'\s+'));
        if (cols.isNotEmpty) total += int.tryParse(cols.first) ?? 0;
      }
      return total > 0 ? total : -1;
    } catch (_) {
      return -1;
    }
  }

  /// 查询可用空间；拿不到返回 null（调用方据 null 跳过预检，宁放过不误杀）。
  Future<int?> _freeBytes() async {
    try {
      final v = await _system
          .invokeMethod<int>('freeBytes')
          .timeout(const Duration(seconds: 2));
      return (v != null && v >= 0) ? v : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ModelDownloadOutcome> downloadModel(
    String targetLang, {
    bool force = false,
  }) async {
    final lang = mlkitLanguageOf(targetLang);
    if (lang == null) return ModelDownloadOutcome.unsupported;

    // 存储先查。空间不够时下载会一路跑到超时上限才失败，用户白等十分钟；
    // 而且这种失败在自己这里是「超时」，在用户眼里是「这 App 下不了东西」。
    final free = await _freeBytes();
    if (free != null && free < minFreeBytes) {
      return ModelDownloadOutcome.noSpace;
    }

    // 无 GMS 时 downloadModel 同样**不抛异常**，直接返回 true 假装成功
    // （与 isModelDownloaded 只返 false 是同一个坑）。不加这道判断，UI 会把
    // 语种标成「已下载」，用户之后每次翻译还是失败，且无从恢复。
    if (!await isAvailable()) {
      return _unavailable == EngineUnavailableReason.noGms
          ? ModelDownloadOutcome.unsupported
          : ModelDownloadOutcome.noGmsHealthy;
    }

    final manager = OnDeviceTranslatorModelManager();
    // 决策：不强制 Wi-Fi（原型允许蜂窝下载）。
    //
    // **不 await 插件返回的 Future**：真机实测（PCHM00 / 国内网络）这个
    // Future 会挂很久不返回，而模型其实已经在后台下好了 —— 日语包就是这
    // 样下下来的。如果 await 它，按钮会一直停在「正在下载」，用户以为卡死。
    // 改成「触发 + 轮询 isModelDownloaded」，以文件真正落盘为判据；同时把
    // 结果收敛成确定的值，UI 才能给出准确反馈。
    try {
      unawaited(
        manager
            .downloadModel(lang.bcpCode, isWifiRequired: false)
            .catchError((_) => false),
      );
    } catch (_) {
      return ModelDownloadOutcome.unsupported;
    }

    final clock = Stopwatch()..start();
    final hardLimit = downloadTimeout;
    final samples = <_RxSample>[];
    final baseRx = await _rxBytes();
    // 拿不到流量表（部分 ROM 两条通道都失效）：所有流量判据作废，
    // 只能等到总上限。宁可慢，也不能凭空判失败。
    var blind = baseRx < 0;
    if (!blind) samples.add(_RxSample(Duration.zero, baseRx));

    // force = 用户看过「网络不通」的提示后仍要再试一次。
    // 此时跳过首次探测（别 12s 就把他劝退），但保留卡死检测 —— 只是把窗口
    // 放宽一倍，让他多等一会儿，而不是傻等十分钟。
    var probeDone = force;
    final stallLimit = force ? stallWindow * 2 : stallWindow;

    while (true) {
      // **先查落盘，再判超时**。顺序反了会有一个很坑的后果：用户把 App 切到
      // 后台几分钟，回来时早已越过总上限，第一次循环就直接 break 成 timeout，
      // 而模型其实在后台下好了 —— 用户看到「下载失败」，点一下重试又立刻变成
      // 「已下载」。多花一次通道调用，换掉这个自相矛盾。
      if (await isModelDownloaded(targetLang)) return ModelDownloadOutcome.success;
      if (clock.elapsed >= hardLimit) break;

      // 步长三选一取最小：采样间隔 / 首次探测窗口 / 剩余时间。
      // 少了后两项会出现两种错：探测窗口比采样间隔短时白等一个间隔；
      // 剩余时间比采样间隔短时睡过头，越界后直接退出、没机会查落盘。
      var step = sampleInterval;
      if (!probeDone && trafficProbeWindow < step) step = trafficProbeWindow;
      final remaining = hardLimit - clock.elapsed;
      if (remaining < step) step = remaining;
      await Future<void>.delayed(step);

      // 睡完再查一次：模型恰好在这一步落盘的情况很常见（GMS 下完不代表
      // Future 返回），不查就会把「刚下好」报成 timeout。
      if (await isModelDownloaded(targetLang)) return ModelDownloadOutcome.success;
      if (clock.elapsed >= hardLimit) break;
      if (blind) continue;

      final now = await _rxBytes();
      if (now < 0) {
        blind = true;
        continue;
      }
      final t = clock.elapsed;
      samples.add(_RxSample(t, now));
      // 只留最近两个窗口的采样，避免长下载攒出几千条。
      samples.removeWhere((s) => t - s.at > stallLimit * 2);

      // 阶段一：首次探测。窗口走完再看总增量，几乎没数据就是到不了 CDN。
      if (!probeDone && t >= trafficProbeWindow) {
        probeDone = true;
        final delta = now - baseRx;
        debugPrint('[MT] probe $targetLang delta=$delta '
            'threshold=$trafficProbeThreshold force=$force');
        if (delta < trafficProbeThreshold) {
          return ModelDownloadOutcome.noTraffic;
        }
      }

      // 阶段二：卡死检测。滚动窗口内增量太低 = 已经不动了。
      // 必须在探测窗口之后才开始判，否则和阶段一重复。
      if (t >= stallWindow) {
        final startRx = _windowStartRx(samples, t - stallLimit);
        final delta = now - startRx;
        if (delta < stallThreshold) {
          debugPrint('[MT] stalled $targetLang delta=$delta '
              'window=${stallLimit.inMilliseconds}ms');
          return ModelDownloadOutcome.stalled;
        }
      }
    }
    return ModelDownloadOutcome.timeout;
  }

  /// 取窗口起点（不晚于 [cutoff] 的最后一个采样）。
  ///
  /// 窗口还没攒满时返回最早的采样，此时增量就是「总增量」，
  /// 与阶段一的判据同义，不会提前误判。
  static int _windowStartRx(List<_RxSample> samples, Duration cutoff) {
    var best = samples.first.rx;
    for (final s in samples) {
      if (s.at > cutoff) break;
      best = s.rx;
    }
    return best;
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async {
    if (text.trim().isEmpty) return const TranslateResult.fail(TranslateFailure.badInput);

    final src = mlkitLanguageOf(sourceLang);
    final tgt = mlkitLanguageOf(targetLang);
    if (src == null || tgt == null) {
      return const TranslateResult.fail(TranslateFailure.langUnsupported);
    }
    if (!await isAvailable()) {
      return const TranslateResult.fail(TranslateFailure.engineUnavailable);
    }
    // 模型没下就直说：不开这道检查，ML Kit 会挂在那里等在线下载，
    // 12 秒后落进 timeout 分支提示「设备性能不足」，把网络问题说成性能问题。
    //
    // 这里**不做网络探测**：实测（PCHM00 / 无代理）`firebaseinstallations`
    // 超时、`google.com` 超时，但语种模型照样能下（走 dl.google.com 那条
    // CDN）。按域名可达性预判会把「能下」误判成「下不了」，反而拦住用户。
    // 真实能不能下，交给 downloadModel 的轮询结果说话。
    //
    // 分别问、并报出**缺的那个**：两语种都缺时优先报目标语言 —— 用户点
    // 「去下载」是为了看懂译文，先把目标侧补上才有意义。
    final srcReady = await isModelDownloaded(sourceLang);
    final tgtReady = await isModelDownloaded(targetLang);
    if (!srcReady || !tgtReady) {
      return TranslateResult.fail(
        TranslateFailure.modelMissing,
        missingLang: tgtReady ? sourceLang : targetLang,
      );
    }

    try {
      final key = '${src.bcpCode}->${tgt.bcpCode}';
      if (_translator == null || _pairKey != key) {
        await _translator?.close();
        _translator = OnDeviceTranslator(sourceLanguage: src, targetLanguage: tgt);
        _pairKey = key;
      }
      final out = await _translator!
          .translateText(text)
          .timeout(const Duration(seconds: 12));
      return TranslateResult.ok(out);
    } on TimeoutException {
      return const TranslateResult.fail(TranslateFailure.timeout);
    } catch (e) {
      // 模型未下载时 ML Kit 抛错，归为语种不支持以便 UI 引导下载。
      final msg = e.toString().toLowerCase();
      if (msg.contains('model') && msg.contains('not')) {
        return const TranslateResult.fail(TranslateFailure.langUnsupported);
      }
      return const TranslateResult.fail(TranslateFailure.unknown);
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await _translator?.close();
    } catch (_) {}
    _translator = null;
    _pairKey = null;
  }
}

/// 基于 ML Kit 的 OCR 实现（W7 拍照链路）。
///
/// ML Kit 按**文字系统**分了五个识别器，一个模型认不了所有语言：拉丁 / 中文
/// （含繁体与粤语）/ 日文 / 韩文 / 天城文（印地、马拉地、尼泊尔）。这里按源语种
/// 选对应识别器，识别为空时换一套兜底再试一次（源语言选错、中英混排都很常见，
/// 直接返回空会让用户以为自己拍歪了）。
///
/// 包围盒归一化为 0~1，供 [TranslationOverlay] 按原图比例叠加。
class MlkitOcrService implements OcrService {
  final Map<TextRecognitionScript, TextRecognizer> _recognizers = {};

  /// 语种码 → 脚本识别器。
  ///
  /// 五个脚本之外的语种（俄、阿、泰、希伯来…）统一回落拉丁：引擎没有它们的
  /// 模型，认出来是空，由上层「该语种不支持拍照」的提示拦住，不是靠这里兜。
  ///
  /// 注意上游枚举把天城文拼成了 `devanagiri`（少一个 a），Swift 侧却是
  /// `DevanagariTextRecognizerOptions`（拼写正确）。照官方拼写写这里编译不过。
  static TextRecognitionScript scriptForLang(String? lang) {
    final c = (lang ?? '').toLowerCase();
    // `yue` 粤语与 `zh-Hant` 繁体共用中文识别器（同一套汉字模型）。
    if (c.startsWith('zh') || c == 'yue') return TextRecognitionScript.chinese;
    if (c == 'ja') return TextRecognitionScript.japanese;
    if (c == 'ko') return TextRecognitionScript.korean;
    if (c == 'hi' || c == 'mr' || c == 'ne') {
      return TextRecognitionScript.devanagiri;
    }
    return TextRecognitionScript.latin;
  }

  /// 空结果时的第二套识别器。
  ///
  /// 只重试一次——每多跑一遍，拍照到出字的时间就翻倍。拉丁与中文互相救（中文页
  /// 拍英文招牌、英文页拍中英混排都是常见情况）；日/韩/天城字形差异太大，切了
  /// 也是空，只回落拉丁。
  static TextRecognitionScript fallbackFor(TextRecognitionScript s) =>
      s == TextRecognitionScript.latin
          ? TextRecognitionScript.chinese
          : TextRecognitionScript.latin;

  TextRecognizer _recognizerFor(TextRecognitionScript script) =>
      _recognizers[script] ??= TextRecognizer(script: script);

  @override
  Future<bool> isAvailable() async => true;

  /// 按 [lang] 选识别器识别；主识别器结果为空时换一套兜底重试一次。
  Future<OcrResult> recognizeWithScript(String imagePath, {String? lang}) async {
    final primary = scriptForLang(lang);
    final result = await _recognizeOnce(imagePath, primary);
    if (result.blocks.isNotEmpty) return result;

    final backup = fallbackFor(primary);
    if (backup == primary) return result;
    final retry = await _recognizeOnce(imagePath, backup);
    if (retry.blocks.isEmpty) return result;
    // 打出来是为了线上看源语言选错的比例，不额外提示用户（他已经拿到结果了）。
    debugPrint('[OCR] lang=$lang 主识别器 $primary 结果为空，改用 $backup 后成功');
    return retry;
  }

  /// 单次识别：指定脚本，一次 processImage。
  Future<OcrResult> _recognizeOnce(
    String imagePath,
    TextRecognitionScript script,
  ) async {
    final recognizer = _recognizerFor(script);
    final input = InputImage.fromFilePath(imagePath);

    // 取原图尺寸做归一化基准。
    double imgW = 0, imgH = 0;
    try {
      final bytes = await File(imagePath).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      imgW = frame.image.width.toDouble();
      imgH = frame.image.height.toDouble();
      frame.image.dispose();
      codec.dispose();
    } catch (_) {}

    final text = await recognizer.processImage(input);
    final w = imgW, h = imgH;
    final blocks = <OcrBlock>[];

    /// 一行（或没有行信息时的整段）→ 一个 OcrBlock。
    void push(String raw, ui.Rect rect, List<Point<int>> corners, List<String> langs) {
      final t = raw.replaceAll('\n', ' ').trim();
      if (t.isEmpty) return;
      final bw = w > 0 ? w : rect.right;
      final bh = h > 0 ? h : rect.bottom;
      if (bw <= 0 || bh <= 0) return;
      // ML Kit 的角点顺时针排列，P0→P1 就是文字走向；以前只取了 text+bbox，
      // 竖排/旋转照片的译文才会被横着写回去。这里把方向信息接回来。
      var angle = 0;
      if (corners.length >= 2) {
        final p0 = corners[0];
        final p1 = corners[1];
        angle = quarterTurnFromVector(p1.x - p0.x, p1.y - p0.y) * 90;
      }
      blocks.add(OcrBlock(
        text: t,
        left: (rect.left / bw).clamp(0.0, 1.0),
        top: (rect.top / bh).clamp(0.0, 1.0),
        width: (rect.width / bw).clamp(0.0, 1.0),
        height: (rect.height / bh).clamp(0.0, 1.0),
        angle: angle,
        rtl: languagesAreRtl(langs),
      ));
    }

    for (final b in text.blocks) {
      // 按**行**成块，不按段。ML Kit 会把间距近的相邻行归进同一段（奖牌上的
      // 「标题 + 副标题」就是一段），整段翻译会把两行拼成一句话、再塞进跨两行
      // 的框：译文语义崩、字号被压成蚂蚁、位置还掉进两行之间的空档。
      if (b.lines.isEmpty) {
        push(b.text, b.boundingBox, b.cornerPoints, b.recognizedLanguages);
        continue;
      }
      for (final line in b.lines) {
        push(line.text, line.boundingBox, line.cornerPoints, line.recognizedLanguages);
      }
    }
    return OcrResult(fullText: text.text.trim(), blocks: blocks);
  }

  @override
  Future<OcrResult> recognize(String imagePath, {String? lang}) =>
      recognizeWithScript(imagePath, lang: lang);

  /// 内存图片：ML Kit 只接受文件路径，先落临时文件再走同一条链路，用完即删。
  @override
  Future<OcrResult> recognizeBytes(List<int> bytes, {String? lang}) async {
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/ocr_${DateTime.now().microsecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(bytes, flush: true);
    try {
      return await recognizeWithScript(file.path, lang: lang);
    } finally {
      // Windows / 部分 Android 上句柄释放有延迟，删除失败不影响结果。
      for (var i = 0; i < 3; i++) {
        try {
          if (await file.exists()) await file.delete();
          break;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
    }
  }

  /// 关掉所有已创建的识别器。
  ///
  /// 稳态最多两个（主 + 兜底），但用户可能在一次会话里换过多种源语言，
  /// 所以按 map 全关，不能只关拉丁与中文。
  @override
  Future<void> dispose() async {
    for (final r in _recognizers.values) {
      try {
        await r.close();
      } catch (_) {}
    }
    _recognizers.clear();
  }
}
