import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device_tier.dart';
import '../../core/diag.dart';
import '../../core/infer_gate.dart';
import '../package_unpacker.dart';
import 'pcm_utils.dart';
import 'zh_g2p.dart';

/// 一次合成的结果。[samples] 是 24 kHz 单声道浮点波形。
class KokoroPcm {
  const KokoroPcm({
    required this.samples,
    required this.sampleRate,
    required this.elapsedMs,
  });

  final Float32List samples;
  final int sampleRate;
  final int elapsedMs;

  bool get isEmpty => samples.isEmpty;

  Duration get duration => Duration(
        microseconds: samples.isEmpty
            ? 0
            : (samples.length * 1000000 / sampleRate).round(),
      );
}

/// Kokoro-82M int8 端侧推理（中文播报）。
///
/// 为什么从 MeloTTS 换过来：MeloTTS 的语音内噪声底（6–8 kHz）实测 −61.9 dBFS，
/// 而 Kokoro 是 −68~−70，同一响度下低 7 dB 以上 —— 用户听到的「沙沙」就是它，
/// 属于模型代差，任何后处理都改不掉。Matcha 虽然 6–8k 稍好，但 2–6k 更差
/// （听感是「杂音」）且数据集仅限非商用，已否决。
///
/// 资源包 `tts.all` 里三个文件（xz 压缩，下载后由 [PackageUnpacker] 解开）：
/// - `model.onnx`      input_ids[int64] + style[1,256] + speed[1] → waveform（24 kHz）
/// - `zh_g2p.json`     中文音素表（见 [ZhG2p]）
/// - `voice.npy`       单音色风格表 `[510, 1, 256]` float32，第 i 行 =「i 个 token」时的向量
///
/// **包根**就是这三个文件，而多语种的 [SupertonicTtsEngine] 整批落在 `onnx/`
/// 子目录里 —— 这也是两个引擎能共用 `tts.all` 一个包、却互不干扰的原因。
///
/// int8 量化后 91 MB（fp32 是 310 MB）。**解码器尾部 28 个卷积与 atan2 分支保留 fp32**：
/// 尾部直接产波形，量化噪声没机会被后续层平滑；atan2 的分母量化后会出现精确 0，
/// `0/0` 会把整条输出打成 NaN（第一版量化就栽在这）。
class KokoroTtsEngine {
  static const String packageId = 'tts.all';

  static const int sampleRate = 24000;

  /// Kokoro 的 positional embedding 只到 510，超过要切段。
  static const int _maxTokens = 510;

  /// 每个 token 的风格向量维度。
  static const int _styleDim = 256;

  KokoroTtsEngine();

  /// 保留 runtime 引用：native 侧的环境对象随它一起创建，如果只留局部变量，
  /// 函数返回后可能被回收，后续 `session.run` 会读到已释放的 env。
  // ignore: unused_field
  OnnxRuntime? _ort;
  OrtSession? _session;
  ZhG2p? _g2p;
  Map<String, int>? _vocab;
  Float32List? _style;

  String? _loadedDir;
  bool _loading = false;
  bool _busy = false;

  /// 打断标记：一次合成可能切成很多段（每段 510 token），段与段之间检查它。
  /// 单次 `session.run` 内部无法中断，所以「停」最多晚一段（几十~几百毫秒）。
  bool _cancelled = false;

  bool get isBusy => _busy;
  bool get isLoaded => _loadedDir != null;

  /// 安卓与 iOS 都走同一套 Dart 推理。
  ///
  /// 早前这里只放 Android，注释写的是「iOS 需要另配 xcframework」—— 那个前提
  /// **已经不成立**：底层 `flutter_onnxruntime` 的 podspec 自己 `dependency
  /// 'onnxruntime-objc'`（SPM 则由 Package.swift 拉 ORT 1.28），而 ASR 在 iOS 上
  /// 就是用同一个包跑的（20 轮实测、常驻 1.05 GB），说明 iOS 链接早通了。
  static bool get isPlatformSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// 开启门槛（按平台分，原因不同）。
  ///
  /// Android 5000：`MemTotal` 比标称少 300~500 MB，写 6000 会把标称 6 GB 的
  /// 机型全部误杀。
  ///
  /// iOS 3000：`totalRamMb` 取的是 `ProcessInfo.physicalMemory`（真实物理内存，
  /// 不打折），iPhone XS Max 报 3779。iOS 的杀手是 jetsam 而不是「内存用满」，
  /// ASR 1.05 GB + Kokoro 约 0.3 GB 在 3 GB 机型上仍有余量；2 GB 的 iPhone 8
  /// 留在门槛外 —— 那台单跑 ASR 就已经贴到 jetsam 边缘。
  static int get minRamMb =>
      defaultTargetPlatform == TargetPlatform.iOS ? 3000 : 5000;

  /// 测试用强制开关：`flutter run --dart-define=KOKORO_FORCE=true`。
  static const bool forceEnabled = bool.fromEnvironment('KOKORO_FORCE');

  static bool? _allowed;

  static Future<bool> isAvailable() async {
    if (!isPlatformSupported) return false;
    final cached = _allowed;
    if (cached != null) return cached;
    var ok = true;
    if (!forceEnabled) {
      final ram = await DeviceProbe.totalRamMb();
      if (ram != null) ok = ram >= minRamMb;
    }
    _allowed = ok;
    return ok;
  }

  /// 资源包目录：优先应用私有 support（正式下载落点），回退外部私有（开发期 adb push）。
  ///
  /// 进目录前先确保压缩包已解压：manifest 里登记的是 `model.onnx.xz`，
  /// 下载完成后 [PackageUnpacker] 会把它解成 `model.onnx` 并删掉压缩包；
  /// 若上次解压被打断（下载完立刻杀进程），这里补一次。
  Future<Directory?> resolveModelDir() async {
    final support = await getApplicationSupportDirectory();
    final inner = Directory('${support.path}/models/$packageId');
    await PackageUnpacker.ensure(inner);
    if (await _looksComplete(inner)) return inner;
    // 外部私有目录只有 Android 有；iOS / 桌面调它直接抛 UnsupportedError。
    // 不能因为「取不到退路」就把整件事判成失败 —— iOS 上包就在主目录里好端端的，
    // 让它抛出去会表现成「资源包不完整，请删除后重新下载」。
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        final dev = Directory('${ext.path}/models/$packageId');
        await PackageUnpacker.ensure(dev);
        if (await _looksComplete(dev)) return dev;
      }
    } catch (_) {
      // 没有外部目录，就当没有这条退路。
    }
    return null;
  }

  /// 三个文件缺一不可：模型 + 音素表 + 音色。缺任一个都不该建会话，
  /// 给出「未下载」而不是「合成失败」——后者会让用户反复点播报。
  Future<bool> _looksComplete(Directory dir) async {
    final model = File('${dir.path}/model.onnx');
    final g2p = File('${dir.path}/zh_g2p.json');
    final voice = File('${dir.path}/voice.npy');
    return await model.exists() && await g2p.exists() && await voice.exists();
  }

  /// 建会话。首次约 1~3 s（91 MB 权重 + 2 MB 音素表），进页面前预热。
  Future<bool> ensureLoaded() async {
    if (_loadedDir != null) return true;
    if (_loading) return false;
    _loading = true;
    final sw = Stopwatch()..start();
    await diagLog('tts: 开始加载(kk) footprint=${await diagFootprintMb()}MB',
        sync: true);
    try {
      final dir = await resolveModelDir();
      if (dir == null) return false;

      final g2p = await ZhG2p.loadFromFile('${dir.path}/zh_g2p.json');
      if (g2p == null) return false;
      final style = await _readNpy('${dir.path}/voice.npy');
      if (style == null || style.isEmpty) return false;

      final vocab = (await rootBundle.loadString('packages/kunjingai_offline_translate/assets/tts/kokoro_vocab.json'));
      final decoded = jsonDecodeMap(vocab);
      if (decoded == null || decoded.isEmpty) return false;

      final ort = OnnxRuntime();
      final sess = await ort.createSession('${dir.path}/model.onnx');

      _g2p = g2p;
      _style = style;
      _vocab = decoded;
      _ort = ort;
      _session = sess;
      _loadedDir = dir.path;
      await diagLog('tts: 就绪(kk) ${sw.elapsedMilliseconds}ms '
          'footprint=${await diagFootprintMb()}MB', sync: true);
      return true;
    } catch (e) {
      await diagLog('tts: 加载失败(kk) ${e.runtimeType}: $e', sync: true);
      debugPrint('KokoroTts: ensureLoaded failed: $e');
      return false;
    } finally {
      _loading = false;
    }
  }

  /// 合成并**在内部完成音素化**。返回已归一化的 24 kHz 波形（可直接进 WAV）。
  ///
  /// 归一化不留给调用方：Kokoro 原始峰值只有 0.18~0.31，比商业 TTS 低约 10 dB，
  /// 不抬到 0.9 就是「有声音但很小」。
  Future<KokoroPcm?> synthesize(String text, {double speed = 1.0}) async {
    final sess = _session;
    final g2p = _g2p;
    final style = _style;
    if (sess == null || g2p == null || style == null) return null;

    final content = text.trim();
    if (content.isEmpty) return null;

    _busy = true;
    _cancelled = false;
    final started = DateTime.now();
    try {
      final phonemes = g2p.phonemize(content);
      final ids = _tokenize(phonemes);
      if (ids.isEmpty) return null;

      final out = <double>[];
      for (final chunk in _chunk(ids)) {
        if (_cancelled) return null;
        // 每个 chunk 单独进闸，块间让位给识别/翻译（见 [InferGate]）。
        final wav = await InferGate.instance.run(
          InferGate.tts,
          'tts',
          () => _runChunk(sess, chunk, style, speed),
        );
        if (wav.isEmpty) continue;
        if (out.isEmpty) {
          out.addAll(wav);
          continue;
        }
        // 分段拼接处做 20ms 交叉淡化：直接首尾相接会在接缝处产生波形跳变，
        // 听起来就是「咔」一下、像卡了一帧。
        final fade = math.min(240, math.min(wav.length, out.length));
        for (var i = 0; i < fade; i++) {
          final t = i / fade;
          final at = out.length - fade + i;
          out[at] = out[at] * (1 - t) + wav[i] * t;
        }
        out.addAll(wav.sublist(fade));
      }
      if (_cancelled || out.isEmpty) return null;

      return KokoroPcm(
        samples: PcmUtils.normalizeForPlayback(Float32List.fromList(out)),
        sampleRate: sampleRate,
        elapsedMs: DateTime.now().difference(started).inMilliseconds,
      );
    } catch (e) {
      debugPrint('KokoroTts: synthesize failed: $e');
      return null;
    } finally {
      _busy = false;
    }
  }

  /// 打断当前合成。下一次段循环检查到标记就不再继续，已产出的部分直接丢弃。
  void cancel() => _cancelled = true;

  Future<void> unload() async {
    if (_loadedDir == null) return;
    _loadedDir = null;
    _g2p = null;
    _style = null;
    try {
      await _session?.close();
    } catch (_) {}
    _session = null;
    _ort = null;
  }

  Future<void> dispose() async {
    cancel();
    await unload();
  }

  Future<Float32List> _runChunk(
    OrtSession sess,
    List<int> ids,
    Float32List style,
    double speed,
  ) async {
    // 风格向量按 token 数索引：Kokoro 训练时最多 510 行，多出来的用最后一行。
    final rows = style.length ~/ _styleDim;
    final row = ids.length < rows ? ids.length : rows - 1;
    final styleRow = Float32List.sublistView(
      style,
      row * _styleDim,
      (row + 1) * _styleDim,
    );

    final feeds = {
      'input_ids': await OrtValue.fromList(Int64List.fromList(ids), [1, ids.length]),
      'style': await OrtValue.fromList(styleRow, [1, _styleDim]),
      'speed': await OrtValue.fromList(Float32List.fromList([speed]), [1]),
    };
    try {
      final res = await sess.run(feeds);
      final wavValue = res['waveform'];
      if (wavValue == null) return Float32List(0);
      final raw = await wavValue.asFlattenedList();
      await wavValue.dispose();
      if (raw is Float32List) return raw;
      return Float32List.fromList(raw.map((e) => (e as num).toDouble()).toList());
    } finally {
      for (final v in feeds.values) {
        await v.dispose();
      }
    }
  }

  List<int> _tokenize(String phonemes) {
    final v = _vocab;
    if (v == null) return const [];
    final ids = <int>[];
    for (final ch in phonemes.split('')) {
      final id = v[ch];
      if (id != null) ids.add(id);
    }
    return ids;
  }

  /// 按 510 上限切段，优先在空格/标点处断开，避免把词劈两半。
  List<List<int>> _chunk(List<int> ids) {
    if (ids.length <= _maxTokens) return [ids];
    final v = _vocab!;
    final spaceIds = {v[' '] ?? 16};
    final chunks = <List<int>>[];
    var start = 0;
    while (start < ids.length) {
      var end = start + _maxTokens;
      if (end >= ids.length) {
        chunks.add(ids.sublist(start));
        break;
      }
      var cut = end;
      for (var i = end - 1; i > start + _maxTokens ~/ 2; i--) {
        if (spaceIds.contains(ids[i])) {
          cut = i;
          break;
        }
      }
      chunks.add(ids.sublist(start, cut));
      start = cut;
    }
    return chunks;
  }

  /// 读 `<f4` 的 npy（一维或多维），跳过头部后当 float32 小端连续数组。
  static Future<Float32List?> _readNpy(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      if (bytes.length < 10 || bytes[0] != 0x93) return null;
      final major = bytes[6];
      final headerLen = major == 1
          ? bytes[8] | (bytes[9] << 8)
          : bytes[8] | (bytes[9] << 8) | (bytes[10] << 16) | (bytes[11] << 24);
      final offset = (major == 1 ? 10 : 12) + headerLen;
      if (offset >= bytes.length) return null;
      final n = (bytes.length - offset) ~/ 4;
      final bd = ByteData.sublistView(bytes, offset);
      final out = Float32List(n);
      for (var i = 0; i < n; i++) {
        out[i] = bd.getFloat32(i * 4, Endian.little);
      }
      return out;
    } catch (_) {
      return null;
    }
  }
}

/// `kokoro_vocab.json` 是「音素 → id」的扁平表，单独抽出来方便测试替换。
@visibleForTesting
Map<String, int>? jsonDecodeMap(String raw) {
  try {
    final m = jsonDecode(raw) as Map<String, dynamic>;
    return m.map((k, v) => MapEntry(k, (v as num).toInt()));
  } catch (_) {
    return null;
  }
}
