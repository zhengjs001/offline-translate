import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

/// Kokoro-82M 端侧推理。
///
/// 资源包 `tts.kokoro-82m` 里两个文件：
/// - `kokoro-v1.0.onnx`    input_ids[int64] + style[1,256] + speed[1] → waveform（24kHz 单声道）
/// - `voices-v1.0.bin`     **不是裸二进制，是 ZIP**，内含 54 个 `<voice>.npy`，
///                         每个 `.npy` 是 `[510, 1, 256]` float32：第 i 行是「i 个 token」时的风格向量
///
/// 音素化不在这里做：见 `zh_g2p.dart`，本类只吃已经空格分好组的 IPA 串。
class KokoroTtsEngine {
  static const int sampleRate = 24000;

  /// Kokoro 的 positional embedding 只到 510，超过要切段。
  static const int _maxTokens = 510;

  late final OnnxRuntime _ort;
  late OrtSession _session;
  Map<String, int>? _vocab;
  final Map<String, Float32List> _voiceCache = {};

  String? _dir;
  bool _loaded = false;
  bool _busy = false;

  bool get isLoaded => _loaded;
  bool get isBusy => _busy;

  Future<void> ensureLoaded(String modelDir) async {
    if (_loaded) return;
    _ort = OnnxRuntime();
    _session = await _ort.createSession('$modelDir/kokoro-v1.0.onnx');
    _vocab = (jsonDecode(await rootBundle.loadString('assets/tts/kokoro_vocab.json'))
            as Map<String, dynamic>)
        .map((k, v) => MapEntry(k, v as int));
    _dir = modelDir;
    _loaded = true;
  }

  Future<void> dispose() async {
    if (!_loaded) return;
    await _session.close();
    _voiceCache.clear();
    _loaded = false;
  }

  /// 合成整句。返回 24kHz、-1..1 的浮点波形。
  Future<Float32List> synthesize(
    String phonemes, {
    String voice = 'zf_xiaobei',
    double speed = 1.0,
  }) async {
    if (!_loaded) throw StateError('TTS engine not loaded');
    if (_busy) throw StateError('TTS engine busy');
    _busy = true;
    try {
      final ids = _tokenize(phonemes);
      if (ids.isEmpty) return Float32List(0);
      final style = await _voice(voice);

      final out = <double>[];
      for (final chunk in _chunk(ids)) {
        final wav = await _runChunk(chunk, style, speed);
        if (out.isEmpty) {
          out.addAll(wav);
          continue;
        }
        // 分段拼接处做 20ms 交叉淡化：直接首尾相接会在接缝处产生一个
        // 波形跳变，听起来就是「咔」一下、像卡了一帧。
        final fade = math.min(240, math.min(wav.length, out.length));
        for (var i = 0; i < fade; i++) {
          final t = i / fade;
          final at = out.length - fade + i;
          out[at] = out[at] * (1 - t) + wav[i] * t;
        }
        out.addAll(wav.sublist(fade));
      }
      return normalizeForPlayback(Float32List.fromList(out));
    } finally {
      _busy = false;
    }
  }

  Future<Float32List> _runChunk(List<int> ids, Float32List style, double speed) async {
    final inputIds = Int64List.fromList(ids);
    // 风格向量按 token 数索引，Kokoro 训练时最多 510，多出来的用最后一行。
    final row = ids.length < style.length ~/ 256 ? ids.length : (style.length ~/ 256) - 1;
    final styleRow = Float32List.sublistView(style, row * 256, (row + 1) * 256);

    final feeds = {
      'input_ids': await OrtValue.fromList(inputIds, [1, ids.length]),
      'style': await OrtValue.fromList(styleRow, [1, 256]),
      'speed': await OrtValue.fromList(Float32List.fromList([speed]), [1]),
    };
    final res = await _session.run(feeds);
    for (final v in feeds.values) {
      await v.dispose();
    }
    final wavValue = res['waveform']!;
    final raw = await wavValue.asFlattenedList();
    await wavValue.dispose();
    return raw is Float32List
        ? raw
        : Float32List.fromList(raw.map((e) => (e as num).toDouble()).toList());
  }

  List<int> _tokenize(String phonemes) {
    final v = _vocab!;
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
      // 往回找一个空格，实在没有就硬切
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

  /// 读 `voices-v1.0.bin` 里指定音色的 `[510, 256]` 风格表（首次才解压，之后缓存）。
  Future<Float32List> _voice(String name) async {
    final cached = _voiceCache[name];
    if (cached != null) return cached;

    final bytes = await File('$_dir/voices-v1.0.bin').readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);
    final entry = archive.files.firstWhere(
      (f) => f.name == '$name.npy',
      orElse: () => throw StateError('voice not found: $name'),
    );
    final data = entry.content as List<int>;
    final style = _parseNpyFloat32(Uint8List.fromList(data));
    _voiceCache[name] = style;
    return style;
  }

  /// 只支持 `<f4` 的一维/多维 npy：跳过头部后当成 float32 小端连续数组。
  static Float32List _parseNpyFloat32(Uint8List bytes) {
    if (bytes.length < 10 || bytes[0] != 0x93) {
      throw const FormatException('not a npy file');
    }
    final major = bytes[6];
    final headerLen = major == 1
        ? bytes[8] | (bytes[9] << 8)
        : bytes[8] | (bytes[9] << 8) | (bytes[10] << 16) | (bytes[11] << 24);
    final offset = (major == 1 ? 10 : 12) + headerLen;
    final n = (bytes.length - offset) ~/ 4;
    final out = Float32List(n);
    final bd = ByteData.sublistView(bytes, offset);
    for (var i = 0; i < n; i++) {
      out[i] = bd.getFloat32(i * 4, Endian.little);
    }
    return out;
  }

  /// 响度归一：去直流 + 峰值拉到 0.9。
  ///
  /// 实测 Kokoro 原始输出峰值只有 0.18~0.31（「Hello」0.18、「Where are you now?」0.30），
  /// 换算下来比商业 TTS 低 10dB 左右 —— 手机外放听就是「有声音但很小」。
  /// 这里统一拉到 0.9 并硬限幅，既提音量也保证句与句之间响度一致。
  static Float32List normalizeForPlayback(Float32List x) {
    if (x.isEmpty) return x;
    var mean = 0.0;
    for (final v in x) {
      mean += v;
    }
    mean /= x.length;

    var peak = 0.0;
    for (final v in x) {
      final a = (v - mean).abs();
      if (a > peak) peak = a;
    }
    // 近乎静音（合成失败/全是停顿）就别强行放大成噪音。
    if (peak < 1e-3) return x;

    // 只放大不压缩：本来就够响的不动，避免把削波引进来。
    final gain = math.min(0.9 / peak, 6.0);
    if (gain <= 1.0) return x;

    final out = Float32List(x.length);
    for (var i = 0; i < x.length; i++) {
      out[i] = ((x[i] - mean) * gain).clamp(-1.0, 1.0);
    }
    return out;
  }

  /// 24kHz 浮点波形 → PCM16 WAV（给 audioplayers 直接播）。
  static Uint8List toWav(Float32List pcm, {int sampleRate = KokoroTtsEngine.sampleRate}) {
    final n = pcm.length;
    final out = Uint8List(44 + n * 2);
    final bd = ByteData.sublistView(out);
    void ascii(int off, String s) {
      for (var i = 0; i < s.length; i++) {
        out[off + i] = s.codeUnitAt(i);
      }
    }

    ascii(0, 'RIFF');
    bd.setUint32(4, 36 + n * 2, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    bd.setUint32(16, 16, Endian.little);
    bd.setUint16(20, 1, Endian.little); // PCM
    bd.setUint16(22, 1, Endian.little); // mono
    bd.setUint32(24, sampleRate, Endian.little);
    bd.setUint32(28, sampleRate * 2, Endian.little);
    bd.setUint16(32, 2, Endian.little);
    bd.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    bd.setUint32(40, n * 2, Endian.little);
    for (var i = 0; i < n; i++) {
      final v = (pcm[i].clamp(-1.0, 1.0) * 32767).round();
      bd.setInt16(44 + i * 2, v, Endian.little);
    }
    return out;
  }
}
