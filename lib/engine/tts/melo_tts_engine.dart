import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device_tier.dart';
import '../package_unpacker.dart';

/// 一次合成的结果。[samples] 是 44.1 kHz 单声道浮点波形。
class MeloPcm {
  const MeloPcm({
    required this.samples,
    required this.sampleRate,
    required this.elapsedMs,
    required this.cancelled,
  });

  final Float32List samples;
  final int sampleRate;
  final int elapsedMs;
  final bool cancelled;

  bool get isEmpty => samples.isEmpty;

  Duration get duration => Duration(
        microseconds: samples.isEmpty
            ? 0
            : (samples.length * 1000000 / sampleRate).round(),
      );
}

/// MeloTTS（中英 VITS）端侧引擎的 Dart 门面。
///
/// 为什么整段推理放在原生侧：MeloTTS 的中文前端要把「字 → 声母/韵母 + 声调」
/// 对齐成两路等长张量（`x` 与 `tones`），声调是独立输入。这套对齐逻辑
/// （含数字/日期/多音字规则）已经在 sherpa-onnx 里跑通并被上游维护，
/// 在 Dart 里重写一遍只会引入「不报错但吐静音」的隐性 bug。
///
/// 分工：
/// - **Dart**：给定语种、拿文本、调原生、归一化、播放；
/// - **原生**：sherpa-onnx `OfflineTts` 建会话 + 合成，返回 float32 PCM。
class MeloTtsEngine {
  static const String packageId = 'tts.melo-zh-en';

  /// VITS 模型只有一个说话人，`sid` 固定 0；保留常量给调用方做语义占位。
  static const String defaultVoice = 'zh_en_female';

  static const MethodChannel _channel = MethodChannel('kunjingai/melo');

  String? _loadedDir;
  bool _loading = false;
  bool _busy = false;

  bool get isBusy => _busy;
  bool get isLoaded => _loadedDir != null;

  /// 当前只有 Android 接了 sherpa-onnx 的 AAR（iOS 需要另配 xcframework）。
  static bool get isPlatformSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 开启门槛：物理内存 5000 MB（`MemTotal` 比标称少 300~500 MB，
  /// 写成 6000 会把所有 6 GB 机型挡在门外，含 MI 9 SE 的 5618 MB）。
  ///
  /// 权重约 177 MB，比 MOSS 的 232 MB 小，门槛沿用同一档即可。
  /// 真正扛不住时 [ensureLoaded] 返回 false，走「未下载/不可用」，不会崩。
  static const int minRamMb = 5000;

  /// 测试用强制开关：`flutter run --dart-define=MELO_FORCE=true`。
  static const bool forceEnabled = bool.fromEnvironment('MELO_FORCE');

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
  /// 下载完成后 `PackageUnpacker` 会把它解成 `model.onnx` 并删掉压缩包；
  /// 若上次解压被打断（下载完立刻杀进程），这里补一次。
  Future<Directory?> resolveModelDir() async {
    final support = await getApplicationSupportDirectory();
    final inner = Directory('${support.path}/models/$packageId');
    await PackageUnpacker.ensure(inner);
    if (await _looksComplete(inner)) return inner;
    final ext = await getExternalStorageDirectory();
    if (ext != null) {
      final dev = Directory('${ext.path}/models/$packageId');
      await PackageUnpacker.ensure(dev);
      if (await _looksComplete(dev)) return dev;
    }
    return null;
  }

  /// 三个文件缺一不可：模型 + 词典 + token 表。缺词典 sherpa 会在原生层
  /// 直接崩（不是抛异常），所以必须先判掉，给出「未下载」而不是「合成失败」。
  Future<bool> _looksComplete(Directory dir) async {
    final model = File('${dir.path}/model.onnx');
    final lexicon = File('${dir.path}/lexicon.txt');
    final tokens = File('${dir.path}/tokens.txt');
    return await model.exists() && await lexicon.exists() && await tokens.exists();
  }

  /// 建会话。首次约 2~3 s（177 MB 权重 + 词典 19.5 万条），进页面前预热。
  Future<bool> ensureLoaded({int threads = 2}) async {
    if (_loadedDir != null) return true;
    if (_loading) return false;
    _loading = true;
    try {
      final dir = await resolveModelDir();
      if (dir == null) return false;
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

  /// 合成一句话。[speed] 1.0 为原速，>1 加快。
  Future<MeloPcm?> synthesize(String text, {double speed = 1.0}) async {
    if (_loadedDir == null) return null;
    final content = text.trim();
    if (content.isEmpty) return null;
    _busy = true;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('synthesize', {
        'text': content,
        'speed': speed,
      });
      if (raw == null) return null;
      final bytes = raw['pcm'] as Uint8List?;
      if (bytes == null || bytes.isEmpty) return null;
      final samples = float32FromNativePcm(bytes);
      return MeloPcm(
        samples: samples,
        sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 44100,
        elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
        cancelled: raw['cancelled'] == true,
      );
    } on PlatformException {
      return null;
    } finally {
      _busy = false;
    }
  }

  /// 打断当前生成（下一次回调返回 0）。原生侧是同步调用，取消后本句直接返回。
  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }

  /// 释放会话（约 177 MB 权重）。切语种或页面退出时调一次。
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
  }
}

/// 把原生侧回的 float32 LE 字节转成波形。
///
/// 坑：通道解码出来的 [Uint8List] 常常是某个更大 buffer 的**切片**，
/// `offsetInBytes` 不保证 4 对齐（真机实测 = 14），直接
/// `buffer.asFloat32List(offsetInBytes, …)` 会抛
/// `RangeError: Offset (14) must be a multiple of BYTES_PER_ELEMENT (4)`，
/// 表现为「点了播报没声音、日志里一条未捕获异常」。
/// 不对齐时复制一份 —— 一句几秒音频约几百 KB，复制开销可忽略。
Float32List float32FromNativePcm(Uint8List bytes) {
  final aligned =
      bytes.offsetInBytes % 4 == 0 ? bytes : Uint8List.fromList(bytes);
  return aligned.buffer
      .asFloat32List(aligned.offsetInBytes, aligned.lengthInBytes ~/ 4);
}
