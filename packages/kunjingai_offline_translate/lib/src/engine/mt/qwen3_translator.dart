import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/diag.dart';
import '../../core/languages.dart';
import '../asr/asr_service.dart';
import '../translator_engine.dart';
import '../tts/tts_service.dart';
import 'qwen3_engine.dart';

/// 把 [Qwen3MtEngine] 接成 `TranslatorEngine`（四个翻译页只认这个接口）。
///
/// **进程内单例**：0.6B int4 常驻约 542 MB，四个页面各 new 一个就是 2 GB 多，
/// 低内存机型立刻被 jetsam 杀掉。由 `AppState.translatorEngine` 持有唯一实例。
///
/// 与 ML Kit 的语义差异：
/// - 语种是**整包覆盖**，没有「按语种下载」这回事。`isModelDownloaded` 对任何
///   语种都返回「包在不在」，`downloadModel` 一律 unsupported（引导去资源页
///   下整包）—— 否则调用方会以为可以像 ML Kit 那样补一个语种。
/// - 首次翻译要 2~4 秒建会话，所以提供 [warmUp]，页面进来就预热。
class Qwen3TranslatorEngine with MtEngineMeta implements TranslatorEngine {
  Qwen3TranslatorEngine({Qwen3MtEngine? engine}) : _mt = engine ?? Qwen3MtEngine();

  final Qwen3MtEngine _mt;

  bool _loading = false;
  Future<void>? _warm;
  String? _issue; // broken / missing

  /// 累计成功翻译的句数，只用于日志节流（见 translate）。
  int _okCount = 0;

  @override
  String get id => MtEngineId.qwen3;

  @override
  Set<String>? get supportedLangs =>
      Languages.forEngine(MtEngineId.qwen3).map((l) => l.code).toSet();

  /// 整包就绪 = 所有语种可用（不按语种细分）。
  @override
  bool get packsReady => _mt.isLoaded;

  bool get isLoaded => _mt.isLoaded;
  bool get loading => _loading;

  /// 包在磁盘上但不完整 / 建不起来。资源页据此退回可下载态。
  bool get broken => _issue == 'broken';

  /// 预热：建会话 + 跑一小段翻译把首次 kernel / 权重页代价付掉。
  Future<void> warmUp() {
    if (_mt.isLoaded) return Future<void>.value();
    return _warm ??= _load().whenComplete(() => _warm = null);
  }

  Future<void> _load() async {
    _loading = true;
    try {
      // 先把 ASR 的 1.05 GB 还回去，再 mmap 这约 542 MB。
      //
      // **顺序是硬要求**：反过来的话，两份大内存会同时在册，那一刻就超了
      // jetsam 线，进程被 SIGKILL —— 根本没机会执行释放。
      //
      // **但语音页里不能这么做**：同传听译 / 面对面正是同时要 ASR 和 MT 的地方，
      // 一踢就变成两边互相踢（ASR 重载 → MT 重载 → …），每轮都是 750 MB 级的
      // mmap + close，真机直接闪退（12-08 就是这么崩的）。所以只在**不在**语音页
      // 时才让 ASR 让位（[AsrService.voiceUiActive]）。
      if (!AsrService.voiceUiActive) {
        await AsrService.instance.unload(reason: 'mt-load');
      }
      final dir = await _mt.resolveModelDir();
      if (dir == null) {
        _issue = 'missing';
        return;
      }
      // 三个内存节点必须落盘：mmap 751 MB 的瞬间是 12-08 那次 SIGKILL 的现场，
      // 而 SIGKILL 不产生 .ips，事后只能靠这几行判断「死在 MT 还是 ASR 上」。
      final fpStart = await diagFootprintMb();
      await diagLog('mt: 开始加载 footprint=${fpStart}MB '
          'voiceUi=${AsrService.voiceUiActive}', sync: true);
      // TTS 是可牺牲的，MT 不是：放不下先让 TTS 还。见 `AsrService._load` 同段。
      await TtsService.instance.releaseIfTight(needMb: 900, reason: 'mt-load');
      await _mt.ensureLoaded(dir.path);
      final fpLoaded = await diagFootprintMb();
      await diagLog('mt: 会话已建 footprint=${fpLoaded}MB '
          'graph=${_mt.loadedGraph}', sync: true);
      _issue = null;
      try {
        await _mt.translate('hello', srcLang: 'en', tgtLang: 'zh', maxNewTokens: 4);
      } catch (e) {
        debugPrint('[MT] 预热失败（不影响可用性）: $e');
      }
      await diagLog('mt: 就绪 footprint=${await diagFootprintMb()}MB');
    } catch (e) {
      // 原来这里是 `catch (_)`：整条失败原因被吞掉，页面只显示「—」，
      // 用户和排查的人都只能看到「不翻译」。
      _issue = 'broken';
      await diagLog('mt: 加载失败 ${e.runtimeType}: $e', sync: true);
    } finally {
      _loading = false;
    }
  }

  @override
  Future<bool> isAvailable() async {
    if (_mt.isLoaded) return true;
    // 只查文件，不建会话：这个判定在「点麦克风」的路径上，建会话要几秒。
    return (await _mt.resolveModelDir()) != null;
  }

  @override
  Future<bool> isModelDownloaded(String targetLang) async {
    if (_mt.isLoaded) return true;
    return (await _mt.resolveModelDir()) != null;
  }

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async {
    // 整包只能走资源页（`mt1`），这里没有「单语种下载」。
    return ModelDownloadOutcome.unsupported;
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async {
    final t = text.trim();
    if (t.isEmpty) return const TranslateResult.fail(TranslateFailure.badInput);
    if (!_mt.isLoaded) {
      await warmUp();
      if (!_mt.isLoaded) {
        await diagLog('mt: 引擎不可用 issue=$_issue $sourceLang→$targetLang',
            sync: true);
        return TranslateResult.fail(
          _issue == 'broken' ? TranslateFailure.unknown : TranslateFailure.engineUnavailable,
        );
      }
    }
    try {
      final out = await _mt.translate(t, srcLang: sourceLang, tgtLang: targetLang);
      if (out.isEmpty) {
        // 空输出是最难查的一种：页面只会显示「—」，看起来像「没翻译」，
        // 但其实是模型吐了空串。落一行，避免又要靠猜。
        await diagLog('mt: 译文为空 $sourceLang→$targetLang 原文${t.length}字');
        return const TranslateResult.fail(TranslateFailure.badInput);
      }
      _okCount++;
      // 每 5 句打一次 footprint：崩溃前是「稳定」还是「单调爬」一眼能看出来。
      // 不 await —— 日志不能拖慢翻译本身。
      if (_okCount <= 2 || _okCount % 5 == 0) {
        unawaited(diagFootprintMb()
            .then((m) => diagLog('mt: 译 #$_okCount footprint=${m}MB')));
      }
      return TranslateResult.ok(out);
    } on StateError catch (e) {
      // 两种 StateError 长得很像但含义完全不同：not loaded（会话没了）和
      // busy（上一句还在解）。日志里必须带上原话，否则一律当成 timeout 处理，
      // 排查时看不出到底是哪一个。
      await diagLog('mt: 翻译被拒 $e $sourceLang→$targetLang');
      return const TranslateResult.fail(TranslateFailure.timeout);
    } catch (e) {
      await diagLog('mt: 翻译失败 ${e.runtimeType}: $e $sourceLang→$targetLang',
          sync: true);
      debugPrint('[MT] 翻译失败: $e');
      return const TranslateResult.fail(TranslateFailure.unknown);
    }
  }

  @override
  Future<void> dispose() async {
    // MT 被释放同样要留痕：语音页中途卸掉它，下一次翻译会重新 mmap 751 MB，
    // 而 `_load()` 里「踢 ASR」的那一步只在非语音页生效 —— 两者叠在一起就是
    // 18:24 那次 1732→905→1743 的抖动来源，没有这行日志根本看不出来。
    final fp = await diagFootprintMb();
    await diagLog('mt: 释放 前=${fp}MB', sync: true);
    await _mt.dispose();
    _issue = null;
    await diagLog('mt: 已释放 后=${await diagFootprintMb()}MB');
  }
}

