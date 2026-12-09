import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device_tier.dart';
import '../../core/diag.dart';
import '../../core/infer_gate.dart';
import 'supertonic_text.dart';

/// 一次合成的结果。[samples] 是 44.1 kHz 单声道浮点波形（-1..1）。
class SupertonicPcm {
  const SupertonicPcm({
    required this.samples,
    required this.sampleRate,
    required this.chunks,
    required this.durationSec,
    required this.elapsedMs,
    required this.cancelled,
  });

  final Float32List samples;
  final int sampleRate;

  /// 切成几段合成的（长句按句号切，段间补静音）。
  final int chunks;

  /// 模型预测的时长，用来核对实际输出有没有跑偏。
  final double durationSec;
  final int elapsedMs;
  final bool cancelled;

  bool get isEmpty => samples.isEmpty;

  Duration get duration => Duration(
        microseconds: samples.isEmpty
            ? 0
            : (samples.length * 1000000 / sampleRate).round(),
      );
}

/// Supertonic-3 端侧引擎（多语种，31 种语言）。
///
/// 四张 ONNX + 一张码点表 + 一个音色 JSON，流水线很短：
///
/// ```
/// 文本 ──NFKD/清洗──▶ <lang>…</lang> ──查码点表──▶ text_ids
///                                                   │
///                    duration_predictor ◀───────────┤
///                          │ 秒数                   │
///                    text_encoder ◀─────────────────┘  → text_emb
///                          │
///    噪声 latent ──vector_estimator × N 步──▶ latent ──vocoder──▶ 44.1 kHz
/// ```
///
/// 三个**必须照抄**的细节，少一个就出废音：
/// 1. **NFKD 是必需的，不是可选清洗**。`unicode_indexer.json` 是长度 65536 的
///    码点表，`é`/`ñ`/`ā` 这些**预组合字符的值是 -1（未训练）**，而组合附加符号
///    U+0301/U+0303 才有正常索引。不做 NFKD，西语/法语/越南语的重音词全部退化，
///    整句听起来像漏字。
/// 2. **语种标签包在文本里**：`<es>hola.</es>`，标签本身也查表变成 id。
///    不给标签模型会按默认语种发音（英语腔）。
/// 3. **-1 要原样传下去**，不能替换成 0。ORT 的 Gather 对负索引取末行，官方就靠
///    这个当 unk ——换成 0 等于把所有生僻字念成同一个「占位符」。
///
/// 与中文引擎的分工：`zh` 走 [KokoroTtsEngine]（int8 91 MB），其余 31 种走这里
/// （380 MB 权重）。两者**不共存**，[unload] 必须在切换语种前调用。
///
/// 资源包是 [kMultiTtsPkgId]（`tts.all`，与中文 Kokoro 共用一个包）：四张图 +
/// `tts.json` + `unicode_indexer.json` 全在包的 `onnx/` 子目录下，`voice_styles/`
/// 在包根。中文那三个文件躺在包根，靠目录分层隔开，见 `kokoro_tts_engine.dart`。
class SupertonicTtsEngine {
  static const String packageId = 'tts.all';

  /// 模型输出固定 44.1 kHz（`tts.json` 的 `ae.sample_rate`）。
  static const int sampleRate = 44100;

  /// 默认音色。包里给了 F1~F5 / M1~M5 共 10 个，M1 是官方示例用的那个。
  static const String defaultVoice = 'M1';

  static const List<String> voices = [
    'F1', 'F2', 'F3', 'F4', 'F5',
    'M1', 'M2', 'M3', 'M4', 'M5',
  ];

  /// 采样步数。官方说 5（低）~ 12（高），默认 8（中）。
  ///
  /// 每多一步就是一次 vector_estimator 前向（244 MB 图），手机上一步约 0.6~1.2 s，
  /// 所以这个值直接决定「点喇叭到出声」的等待。8 是官方默认，不擅自调高。
  static const int defaultSteps = 8;

  /// 语速。官方默认 1.05（略快于原速）。
  static const double defaultSpeed = 1.05;

  /// 支持的 31 种语言标签。与 [SupertonicText.langs] 同源，也与 `tts_router.dart`
  /// 的 `kSupertonicLangs` 必须一致 —— 标签写错模型会在合成阶段才抛
  /// `Invalid language`，UI 看不出原因。
  static const Set<String> langs = SupertonicText.langs;

  /// 开启门槛（按平台分，与 `KokoroTtsEngine.minRamMb` 同一口径）。
  ///
  /// Android 5000：`MemTotal` 比标称少 300~500 MB，写 6000 会把标称 6 GB 的
  /// 机器全部误杀。iOS 3000：`totalRamMb` 是真实 `physicalMemory`，XF Max 报
  /// 3779，而 2 GB 机型（iPhone 8）连 ASR 都贴到 jetsam 边缘。
  ///
  /// 380 MB 权重是四张图里最大那张的 2.4 倍，ORT 建会话还会额外占权重页的
  /// 表结构，常驻明显高于 380 MB。真正建不起来时 `ensureLoaded` 返回 false，
  /// 调用方给「未下载」提示，不会闪退。
  static int get minRamMb =>
      defaultTargetPlatform == TargetPlatform.iOS ? 3000 : 5000;

  /// 测试用强制开关：`--dart-define=SUPERTONIC_FORCE=true`。
  static const bool forceEnabled = bool.fromEnvironment('SUPERTONIC_FORCE');

  static bool? _allowed;

  static Future<bool> isAvailable() async {
    final cached = _allowed;
    if (cached != null) return cached;
    var ok = true;
    if (!forceEnabled) {
      // 复用中文引擎那套探测：拿不到内存时按「放行」处理 —— 不该因为读不到
      // /proc/meminfo 就把功能锁死，真正的兜底是建会话失败时返回 noModel。
      final ram = await _totalRamMb();
      if (ram != null) ok = ram >= minRamMb;
    }
    _allowed = ok;
    return ok;
  }

  /// 探测失败返回 null（调用方按放行处理）。
  ///
  /// iOS 没有 `/proc/meminfo`，改走 `system` 通道的 `physicalMemory` —— 原来这里
  /// 对非 Android 直接返回 null，等于 iOS 上**没有门槛**，2 GB 机型也会去下
  /// 380 MB 的包。
  static Future<int?> _totalRamMb() async {
    if (!Platform.isAndroid) return DeviceProbe.totalRamMb();
    try {
      final s = await File('/proc/meminfo').readAsString();
      final m = RegExp(r'MemTotal:\s*(\d+)\s*kB').firstMatch(s);
      if (m == null) return null;
      return int.parse(m.group(1)!) ~/ 1024;
    } catch (_) {
      return null;
    }
  }

  final OnnxRuntime _ort = OnnxRuntime();
  final math.Random _rng = math.Random(1234);

  OrtSession? _dp;
  OrtSession? _textEnc;
  OrtSession? _vectorEst;
  OrtSession? _vocoder;

  /// 码点 → 模型 embedding 行号。长度 65536，-1 表示未训练（原样下传当 unk）。
  Int32List? _indexer;

  /// 音色向量，按 voice 名缓存（每个 12.8 k 个 float，解析 250 KB JSON）。
  final Map<String, _VoiceStyle> _styles = {};

  String? _loadedDir;
  bool _loading = false;
  bool _busy = false;
  bool _cancelled = false;

  /// 模型配置（`tts.json` 里真正用得到的四个数）。
  int _baseChunkSize = 512;
  int _chunkCompress = 6;
  int _latentDim = 24;

  bool get isLoaded => _loadedDir != null;
  bool get isBusy => _busy;

  /// 资源包目录：优先应用私有 support（正式下载落点），回退外部私有（开发期 adb push）。
  Future<Directory?> resolveModelDir() async {
    final support = await getApplicationSupportDirectory();
    final inner = Directory('${support.path}/models/$packageId');
    if (await _looksComplete(inner)) return inner;
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        final dev = Directory('${ext.path}/models/$packageId');
        if (await _looksComplete(dev)) return dev;
      }
    }
    return null;
  }

  /// 四张图 + 配置 + 码点表，缺一个都建不起会话，提前判掉能给出「没下载」
  /// 而不是「合成失败」。
  Future<bool> _looksComplete(Directory dir) async {
    final onnx = '${dir.path}/onnx';
    for (final f in const [
      'duration_predictor.onnx',
      'text_encoder.onnx',
      'vector_estimator.onnx',
      'vocoder.onnx',
      'tts.json',
      'unicode_indexer.json',
    ]) {
      if (!await File('$onnx/$f').exists()) return false;
    }
    return true;
  }

  /// 建四个会话 + 载码点表。首次在真机上约 1~3 s（380 MB 权重映射）。
  ///
  /// 三个小图先建、大图后建：中途失败时至少能报出「哪张图起不来」。
  Future<bool> ensureLoaded({int threads = 4}) async {
    if (_loadedDir != null) return true;
    if (_loading) return false;
    _loading = true;
    final sw = Stopwatch()..start();
    // 380 MB 权重 + 四张图，是语音页里仅次于 ASR 的第二大户。之前一直没有埋点，
    // 12-09 早上的崩溃只能靠「+355 MB 跳变」反推是它，所以这里必须落数。
    await diagLog('tts: 开始加载(st) footprint=${await diagFootprintMb()}MB',
        sync: true);
    try {
      final dir = await resolveModelDir();
      if (dir == null) return false;
      final onnx = '${dir.path}/onnx';

      final cfg = jsonDecode(await File('$onnx/tts.json').readAsString()) as Map;
      final ae = cfg['ae'] as Map;
      final ttl = cfg['ttl'] as Map;
      _baseChunkSize = (ae['base_chunk_size'] as num?)?.toInt() ?? 512;
      _chunkCompress = (ttl['chunk_compress_factor'] as num?)?.toInt() ?? 6;
      _latentDim = (ttl['latent_dim'] as num?)?.toInt() ?? 24;

      final opts = OrtSessionOptions(intraOpNumThreads: threads);
      _dp = await _ort.createSession('$onnx/duration_predictor.onnx', options: opts);
      _textEnc = await _ort.createSession('$onnx/text_encoder.onnx', options: opts);
      _vocoder = await _ort.createSession('$onnx/vocoder.onnx', options: opts);
      // 244 MB 的大图放最后：前面失败能少释放一个会话。
      _vectorEst = await _ort.createSession('$onnx/vector_estimator.onnx', options: opts);

      _indexer = await _loadIndexer('$onnx/unicode_indexer.json');
      _loadedDir = dir.path;
      await diagLog('tts: 就绪(st) ${sw.elapsedMilliseconds}ms '
          'footprint=${await diagFootprintMb()}MB', sync: true);
      if (verbose) {
        debugPrint('[ST] 加载完成 ${sw.elapsedMilliseconds}ms dir=$_loadedDir');
      }
      return true;
    } catch (e) {
      await diagLog('tts: 加载失败(st) ${e.runtimeType}: $e', sync: true);
      if (verbose) debugPrint('[ST] 加载失败 $e');
      await _closeSessions();
      return false;
    } finally {
      _loading = false;
    }
  }

  static const bool verbose = bool.fromEnvironment('TTS_VERBOSE');

  /// 65536 项码点表。JSON 是纯数字数组，解析成 [Int32List] 后常驻
  /// （256 KB，比每次合成重新解析 260 KB 文本划算）。
  static Future<Int32List> _loadIndexer(String path) async {
    final raw = jsonDecode(await File(path).readAsString()) as List;
    final out = Int32List(65536);
    final n = math.min(raw.length, 65536);
    for (var i = 0; i < n; i++) {
      out[i] = (raw[i] as num).toInt();
    }
    // 表里有缺口时按未训练处理，不要留下 0（0 是合法的 embedding 行）。
    for (var i = n; i < 65536; i++) {
      out[i] = -1;
    }
    return out;
  }

  /// 音色向量。JSON 形如 `{"style_ttl":{"data":[[[50×256]]]},"style_dp":{...}}`，
  /// 官方是三层嵌套，这里摊平成 [Float32List] 直接喂 ORT。
  Future<_VoiceStyle> _style(String voice) async {
    final cached = _styles[voice];
    if (cached != null) return cached;
    final dir = _loadedDir;
    if (dir == null) throw StateError('Supertonic not loaded');
    final path = '$dir/voice_styles/$voice.json';
    final f = File(path);
    if (!await f.exists()) throw StateError('voice $voice not found');
    final j = jsonDecode(await f.readAsString()) as Map;

    Float32List flat(Map m, int n) {
      final data = m['data'] as List;
      final out = Float32List(n);
      var i = 0;
      // 兼容「扁平 / 两层 / 三层嵌套」三种写法，官方是三层。
      void walk(Object? v) {
        if (v is num) {
          if (i < n) out[i++] = v.toDouble();
        } else if (v is List) {
          for (final e in v) {
            walk(e);
          }
        }
      }

      walk(data);
      return out;
    }

    final ttl = j['style_ttl'] as Map;
    final dp = j['style_dp'] as Map;
    final ttlDims = (ttl['dims'] as List).map((e) => (e as num).toInt()).toList();
    final dpDims = (dp['dims'] as List).map((e) => (e as num).toInt()).toList();
    final s = _VoiceStyle(
      ttl: flat(ttl, ttlDims[1] * ttlDims[2]),
      ttlShape: ttlDims,
      dp: flat(dp, dpDims[1] * dpDims[2]),
      dpShape: dpDims,
    );
    _styles[voice] = s;
    return s;
  }

  /// 合成一句。返回 null 表示没加载 / 文本无内容 / 被取消。
  ///
  /// [lang] 必须是 [langs] 里的一个，否则直接判失败 —— 传错标签模型会抛，
  /// 不如在这里拦住。
  Future<SupertonicPcm?> synthesize(
    String text, {
    String lang = 'en',
    String voice = defaultVoice,
    int steps = defaultSteps,
    double speed = defaultSpeed,
  }) async {
    if (_loadedDir == null) return null;
    if (_busy) return null;
    final code = lang.contains('-') ? lang.split('-').first : lang;
    if (!langs.contains(code)) return null;

    final pieces = SupertonicText.chunk(
      text,
      code == 'ja' || code == 'ko' ? 120 : 300,
    );
    if (pieces.isEmpty) return null;

    _busy = true;
    _cancelled = false;
    final sw = Stopwatch()..start();
    try {
      final style = await _style(voice);
      final out = <Float32List>[];
      var predicted = 0.0;
      var done = 0;
      for (final piece in pieces) {
        if (_cancelled) break;
        // 每个 piece 单独进闸：长句会被切成 300 字符一块，块与块之间把线程让给
        // 识别和翻译。合成是三者里优先级最低的（见 [InferGate]）。
        final r = await InferGate.instance.run(
          InferGate.tts,
          'tts',
          () => _infer(piece, code, style, steps, speed),
        );
        if (r == null) break;
        if (out.isNotEmpty) {
          // 段间补 0.3 s 静音：直接拼会让两句话的尾音和首音粘成一个词。
          out.add(Float32List(sampleRate * 3 ~/ 10));
        }
        out.add(r.samples);
        predicted += r.duration;
        done++;
      }
      final flat = _concat(out);
      return SupertonicPcm(
        samples: flat,
        sampleRate: sampleRate,
        chunks: done,
        durationSec: predicted,
        elapsedMs: sw.elapsedMilliseconds,
        cancelled: _cancelled,
      );
    } catch (e) {
      if (verbose) debugPrint('[ST] 合成失败 $e');
      return null;
    } finally {
      _busy = false;
    }
  }

  /// 单段推理：时长 → 文本嵌入 → N 步去噪 → 声码器。
  Future<({Float32List samples, double duration})?> _infer(
    String text,
    String lang,
    _VoiceStyle style,
    int steps,
    double speed,
  ) async {
    final dp = _dp, textEnc = _textEnc, ve = _vectorEst, voc = _vocoder;
    final indexer = _indexer;
    if (dp == null || textEnc == null || ve == null || voc == null || indexer == null) {
      return null;
    }

    final ids = SupertonicText.encode(text, lang, indexer);
    if (ids.isEmpty) return null;
    final t = ids.length;

    final textIds = await OrtValue.fromList(ids, [1, t]);
    final textMask = await OrtValue.fromList(Float32List(t)..fillRange(0, t, 1), [1, 1, t]);
    final styleDp = await OrtValue.fromList(style.dp, style.dpShape);
    final styleTtl = await OrtValue.fromList(style.ttl, style.ttlShape);

    OrtValue? textEmb;
    OrtValue? latents;
    OrtValue? latentMask;
    final stepVals = <String, OrtValue>{};
    try {
      // 1) 时长预测（秒），再按语速缩放。
      final durOut = await dp.run({
        'text_ids': textIds,
        'style_dp': styleDp,
        'text_mask': textMask,
      });
      final durV = durOut['duration']!;
      final durRaw = await durV.asFlattenedList();
      await durV.dispose();
      final duration = (durRaw.first as num).toDouble() / speed;
      if (!duration.isFinite || duration <= 0) return null;

      // 2) 文本嵌入。dp 和 text_encoder 共用 text_ids，所以两者都在同一个
      //    try 里，ids 最后统一释放。
      final embOut = await textEnc.run({
        'text_ids': textIds,
        'style_ttl': styleTtl,
        'text_mask': textMask,
      });
      textEmb = embOut['text_emb']!;
      await textIds.dispose();

      // 3) 噪声 latent：形状按「音频样本数 / (512×6)」向上取整。
      final chunk = _baseChunkSize * _chunkCompress;
      final wavLen = duration * sampleRate;
      final latentLen = ((wavLen + chunk - 1) ~/ chunk).toInt().clamp(1, 1 << 20);
      final dim = _latentDim * _chunkCompress;
      final noise = Float32List(dim * latentLen);
      for (var i = 0; i < noise.length; i++) {
        noise[i] = _gauss();
      }
      latents = await OrtValue.fromList(noise, [1, dim, latentLen]);
      final firstLatent = latents;
      latentMask = await OrtValue.fromList(
        Float32List(latentLen)..fillRange(0, latentLen, 1),
        [1, 1, latentLen],
      );

      final totalV = await OrtValue.fromList(
        Float32List.fromList([steps.toDouble()]),
        [1],
      );
      stepVals['total_step'] = totalV;

      // 4) N 步去噪。每步把上一轮输出直接当下一轮输入，零拷贝回灌。
      //
      // 用局部非空的 [xt] 而不是可空的 [latents] 喂图：ORT 的 run 不接受 null，
      // 而 latents 要在 finally 里兜底释放，只能声明成可空。
      var xt = firstLatent;
      for (var step = 0; step < steps; step++) {
        if (_cancelled) return null;
        final cur = await OrtValue.fromList(
          Float32List.fromList([step.toDouble()]),
          [1],
        );
        final out = await ve.run({
          'noisy_latent': xt,
          'text_emb': textEmb,
          'style_ttl': styleTtl,
          'latent_mask': latentMask,
          'text_mask': textMask,
          'current_step': cur,
          'total_step': totalV,
        });
        await cur.dispose();
        final prev = xt;
        xt = out['denoised_latent']!;
        // 让 finally 释放的是「最新的那个」，别再去碰已经 dispose 的 prev。
        latents = xt;
        // 上一轮的输入是原生张量，GC 不管，不释放累计 8 轮就是几百 MB。
        await prev.dispose();
      }

      // 5) 声码器 → 波形。输出会比预测时长略长（补零到整块），按秒数裁掉尾巴。
      final wavOut = await voc.run({'latent': xt});
      final wavV = wavOut['wav_tts']!;
      final flat = await wavV.asFlattenedList();
      await wavV.dispose();
      final samples = flat is Float32List
          ? flat
          : Float32List.fromList(flat.map((e) => (e as num).toDouble()).toList());
      final want = (duration * sampleRate).round().clamp(1, samples.length);
      return (
        samples: want == samples.length
            ? samples
            : Float32List.sublistView(samples, 0, want),
        duration: duration,
      );
    } finally {
      for (final v in [textIds, textMask, styleDp, styleTtl, textEmb, latents, latentMask, ...stepVals.values]) {
        try {
          await v?.dispose();
        } catch (_) {}
      }
    }
  }

  /// Box–Muller。用固定种子的 [math.Random] 保证同一句两次合成结果一致，
  /// 便于 A/B 与回归比对。
  double _gauss() {
    final u1 = 1.0 - _rng.nextDouble(); // (0,1]，避免 log(0)
    final u2 = _rng.nextDouble();
    return math.sqrt(-2.0 * math.log(u1)) * math.cos(2 * math.pi * u2);
  }

  static Float32List _concat(List<Float32List> parts) {
    var n = 0;
    for (final p in parts) {
      n += p.length;
    }
    final out = Float32List(n);
    var at = 0;
    for (final p in parts) {
      out.setRange(at, at + p.length, p);
      at += p.length;
    }
    return out;
  }

  /// 打断当前合成。下一次步进检查到就退出，不阻塞调用方。
  void cancel() => _cancelled = true;

  Future<void> _closeSessions() async {
    for (final s in [_vectorEst, _vocoder, _textEnc, _dp]) {
      try {
        await s?.close();
      } catch (_) {}
    }
    _vectorEst = null;
    _vocoder = null;
    _textEnc = null;
    _dp = null;
  }

  /// 释放四个会话（约 380 MB 权重）。切到中文前必须调，两者同时驻留会 OOM。
  Future<void> unload() async {
    if (_loadedDir == null) return;
    _loadedDir = null;
    await _closeSessions();
  }

  Future<void> dispose() async {
    cancel();
    await unload();
    _indexer = null;
    _styles.clear();
  }
}

class _VoiceStyle {
  const _VoiceStyle({
    required this.ttl,
    required this.ttlShape,
    required this.dp,
    required this.dpShape,
  });

  final Float32List ttl;
  final List<int> ttlShape;
  final Float32List dp;
  final List<int> dpShape;
}
