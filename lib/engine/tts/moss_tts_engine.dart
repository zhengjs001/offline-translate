import 'dart:async';
import 'dart:io';

import 'package:dart_sentencepiece_tokenizer/dart_sentencepiece_tokenizer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device_tier.dart';

/// 一次合成的结果。[samples] 是 48 kHz 单声道浮点波形。
class MossPcm {
  const MossPcm({
    required this.samples,
    required this.sampleRate,
    required this.frames,
    required this.prefillMs,
    required this.decodeMs,
    required this.codecMs,
    required this.cancelled,
  });

  final Float32List samples;
  final int sampleRate;

  /// 生成的音频帧数，每帧 80 ms（48 kHz / 3840）。
  final int frames;
  final int prefillMs;
  final int decodeMs;
  final int codecMs;
  final bool cancelled;

  bool get isEmpty => samples.isEmpty;

  Duration get duration => Duration(
        microseconds: samples.isEmpty
            ? 0
            : (samples.length * 1000000 / sampleRate).round(),
      );
}

/// MOSS-TTS-Nano（int8）端侧引擎的 Dart 门面。
///
/// 分工：
/// - **分词在 Dart**：`tokenizer.model` 是 SentencePiece BPE（nmt_nfkc 归一化、
///   byte_fallback），由 `dart_sentencepiece_tokenizer` 解析，与官方 `sp.encode`
///   逐 id 一致（15/15 用例核过，含全角标点、emoji、生僻字）。
/// - **推理在原生**：`decode_step` 每步都要回灌整个 KV cache，提示词 270 位置时
///   约 20 MB/步，走通道序列化会比推理本身慢一个数量级。原生侧把 KV 留在
///   ORT 的 `Result` 里零拷贝传递，只做「ids 进 / PCM 出」两次跨语言传递。
///
/// 因此本类只在 Android 可用；iOS 暂无实现，调用方应判「语种不支持」。
class MossTtsEngine {
  static const String packageId = 'tts.moss-nano-int8';

  /// 与 index 里 `sources` 无关，只用于定位本地包目录。
  static const String defaultVoice = 'Xiaoyu';

  /// 模型默认上限：375 帧 × 80 ms = 30 s，超长句要靠调用方切分。
  static const int maxNewFrames = 375;

  static const MethodChannel _channel = MethodChannel('yileme/moss');

  SentencePieceTokenizer? _tokenizer;
  String? _loadedDir;
  bool _loading = false;
  bool _busy = false;

  bool get isBusy => _busy;
  bool get isLoaded => _loadedDir != null;

  /// 只有 Android 有原生实现。
  static bool get isPlatformSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 开启门槛：物理内存 5000 MB。
  ///
  /// 为什么不是 6000：`/proc/meminfo` 的 `MemTotal` **永远小于标称容量**
  /// （内核、保留区、GPU 共享占掉 300~500 MB），标称 6 GB 的机器实测只有
  /// 5.5~5.7 GB。门槛写 6000 等于把所有 6 GB 机型全挡在门外 —— 包括
  /// MI 9 SE（5618 MB）。5000 对应「标称 5.5 GB 以上」，刚好让 6 GB 机型通过、
  /// 4 GB 机型挡掉。
  ///
  /// 理由不是磁盘而是常驻内存：MOSS 权重 232 MB，再加上每步回灌的 KV cache，
  /// 建会话后的常驻会明显高于权重本身。真正扛不住时 [ensureLoaded] 会返回
  /// false，走 [TtsOutcome.noModel]，不会崩。
  static const int minRamMb = 5000;

  /// 测试用强制开关：`flutter run --dart-define=MOSS_FORCE=true`。
  /// 5.6 GB 的测试机（MI 9 SE）靠它才能验证音质与 RTF。
  static const bool forceEnabled = bool.fromEnvironment('MOSS_FORCE');

  static bool? _allowed;

  /// 本机是否允许用 MOSS。探测失败按「放行」处理，与 [DeviceProbe] 的约定一致
  /// （拿不到内存不该把功能锁死），真正的兜底是建会话失败时返回「未就绪」。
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
  Future<Directory?> resolveModelDir() async {
    final support = await getApplicationSupportDirectory();
    final inner = Directory('${support.path}/models/$packageId');
    if (await _looksComplete(inner)) return inner;
    final ext = await getExternalStorageDirectory();
    if (ext != null) {
      final dev = Directory('${ext.path}/models/$packageId');
      if (await _looksComplete(dev)) return dev;
    }
    return null;
  }

  /// 三个文件缺一不可：图谱 + codec。缺任意一个，原生侧建会话会抛，
  /// 这里先判掉可以给出「未下载」而不是「合成失败」。
  Future<bool> _looksComplete(Directory dir) async {
    final manifest = File('${dir.path}/browser_poc_manifest.json');
    final prefill = File('${dir.path}/moss_tts_prefill.onnx');
    final codec = File('${dir.path}/codec/moss_audio_tokenizer_decode_full.onnx');
    final tokenizer = File('${dir.path}/tokenizer.model');
    return await manifest.exists() &&
        await prefill.exists() &&
        await codec.exists() &&
        await tokenizer.exists();
  }

  /// 建会话 + 载分词器。首次调用在真机上约 2~5 s，务必在进入页面前预热。
  Future<bool> ensureLoaded({int threads = 4}) async {
    if (_loadedDir != null) return true;
    if (_loading) return false;
    _loading = true;
    try {
      final dir = await resolveModelDir();
      if (dir == null) return false;
      _tokenizer ??= SentencePieceTokenizer.fromModelFileSync(
        '${dir.path}/tokenizer.model',
      );
      final ok = await _channel.invokeMethod<bool>('ensureLoaded', {
        'dir': dir.path,
        'threads': threads,
      });
      if (ok == true) _loadedDir = dir.path;
      return ok == true;
    } catch (_) {
      return false;
    } finally {
      _loading = false;
    }
  }

  /// 文本 → token ids。空文本或分词器未就绪返回空。
  Int32List tokenize(String text) {
    final tk = _tokenizer;
    if (tk == null || text.isEmpty) return Int32List(0);
    return tk.encode(text).ids;
  }

  /// 合成一句。调用方负责判定 [tokenize] 结果非空。
  ///
  /// [seed] 固定时同一句会得到同一段音频，便于回归比对。
  Future<MossPcm?> synthesize(
    String text, {
    String voice = defaultVoice,
    int maxFrames = maxNewFrames,
    int seed = 1234,
  }) async {
    if (_loadedDir == null) return null;
    final ids = tokenize(text);
    if (ids.isEmpty) return null;
    _busy = true;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('synthesize', {
        'ids': ids,
        'voice': voice,
        'maxFrames': maxFrames,
        'seed': seed,
      });
      if (raw == null) return null;
      final bytes = raw['pcm'] as Uint8List?;
      if (bytes == null || bytes.isEmpty) return null;
      // 原生侧按 float32 LE 传，字节数必然是 4 的整数倍。
      final samples = bytes.buffer.asFloat32List(bytes.offsetInBytes, bytes.lengthInBytes ~/ 4);
      return MossPcm(
        samples: samples,
        sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 48000,
        frames: (raw['frames'] as num?)?.toInt() ?? 0,
        prefillMs: (raw['prefillMs'] as num?)?.toInt() ?? 0,
        decodeMs: (raw['decodeMs'] as num?)?.toInt() ?? 0,
        codecMs: (raw['codecMs'] as num?)?.toInt() ?? 0,
        cancelled: raw['cancelled'] == true,
      );
    } on PlatformException {
      return null;
    } finally {
      _busy = false;
    }
  }

  /// 打断当前生成。原生侧在下一帧退出，不阻塞调用方。
  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }

  /// 释放会话（约 232 MB 权重 + KV）。页面退出或切换语种前调一次，
  /// 否则常驻内存会一直挂着。
  Future<void> unload() async {
    if (_loadedDir == null) return;
    _loadedDir = null;
    try {
      await _channel.invokeMethod<bool>('unload');
    } catch (_) {}
  }

  Future<void> dispose() async {
    await cancel();
    await unload();
    _tokenizer = null;
  }
}
