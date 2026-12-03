import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'bpe_decoder.dart';
import 'token_embedding.dart';
import 'whisper_mel.dart';

/// Qwen3-ASR 的 ONNX 推理封装（encoder + decoder + BPE 解码）。
///
/// 模型来自资源包 `asr.qwen3-asr-0.6b`，目录内包含：
/// - `asr_encoder_fixed_int8.onnx`   mel[1,128,3000] → audio_embeds[390,1024]
/// - `asr_decoder_int8.onnx(.data)`  自回归 decoder，输入 inputs_embeds
/// - `token_embedding.bin`           tied lm_head 反量化出的 token 嵌入表
/// - `vocab.json`                    BPE 词表（decode 用）
///
/// 四个设计上的硬约束：
/// 1. **decoder 只有 inputs_embeds**，没有 input_ids。所以 prompt 的文本 token
///    必须自己查嵌入表；而 `tie_word_embeddings=true`，嵌入表 = lm_head 转置，
///    导出时被剥离，只能离线反量化成 `token_embedding.bin`。
/// 2. **attn_mask 是加性掩码**（模型里被 `Add` 消费），必须传因果掩码
///    0 / -inf；传全 1 会让每个 token 看到未来，输出退化成「骨骨骨」。
/// 3. **图里的 `logits` 被换成 `token_id`**（见 `tool/asr/slim_decoder.py`）。
///    原始 logits 是 [1,S,151936]，prefill 一次 6100 万个数，经 Flutter 平台通道
///    搬 245MB，设备上等于卡死；贪心解码只要最后一个位置，图内 Slice+ArgMax 后
///    每步只回传 1 个 int64。
/// 4. **KV 缓存必须手动释放**：present_* 是原生张量，Dart 侧只有 id，GC 不会回收。
///    每步 92MB，不释放几轮就 OOM。所以每步跑完立刻 dispose 上一轮的 present。
class OnnxAsrEngine {
  static const int _imStart = 151644;
  static const int _imEnd = 151645;
  static const int _audioStart = 151669;
  static const int _audioEnd = 151670;
  static const int _audioPad = 151676;
  static const int _asrText = 151704;
  static const int _language = 11528;

  /// 固定 prompt：system 空 + user 里一个音频占位 + assistant 起始。
  /// 与 Qwen3-ASR 的 chat_template 展开结果逐 token 对齐（system=8948,
  /// user=872, assistant=77091, \n=198）。
  static const List<int> _promptIds = [
    _imStart, 8948, 198, _imEnd, 198,
    _imStart, 872, 198, _audioStart, _audioPad, _audioEnd, _imEnd, 198,
    _imStart, 77091, 198,
  ];

  static const int _nLayers = 28;
  static const int _nKvHeads = 8;
  static const int _headDim = 128;

  late final OnnxRuntime _ort;
  late OrtSession _encoder;
  late OrtSession _decoder;
  late final WhisperMel _mel;
  late final TokenEmbedding _embedding;
  late final BpeDecoder _bpe;

  bool _loaded = false;
  bool _busy = false;

  /// 打开后把各阶段耗时打到 logcat（真机定位慢在哪一段用，发布不开）。
  static bool verbose = false;

  /// 会话参数（真机调优用）。null = 交给 ORT 自己决定。
  static int? intraOpThreads;
  static List<OrtProvider>? providers;

  bool get isLoaded => _loaded;
  bool get isBusy => _busy;

  /// 动态长度 encoder 是否可用。老资源包里只有 fixed 版，没有就走回退路径。
  bool _dynEncoder = false;

  /// 懒加载：首次识别才把 750MB+ 的会话建起来，避免拖慢冷启动。
  Future<void> ensureLoaded(String modelDir) async {
    if (_loaded) return;
    _ort = OnnxRuntime();
    final opts = () {
      if (intraOpThreads == null && providers == null) return null;
      return OrtSessionOptions(intraOpNumThreads: intraOpThreads, providers: providers);
    }();
    // 动态长度版优先：mel 只算真实帧数，30s 音频的 encoder 从 16.7s 掉到个位数。
    // 老包里没这个文件，自动回退到 fixed（仍按 30 秒算，但至少能跑）。
    final dynPath = '$modelDir/asr_encoder_dyn_int8.onnx';
    _dynEncoder = await File(dynPath).exists();
    _encoder = await _ort.createSession(
        _dynEncoder ? dynPath : '$modelDir/asr_encoder_fixed_int8.onnx',
        options: opts);
    _decoder = await _ort.createSession('$modelDir/asr_decoder_int8.onnx', options: opts);
    _mel = WhisperMel();
    _embedding = await TokenEmbedding.load('$modelDir/token_embedding.bin');
    _bpe = BpeDecoder.fromFiles('$modelDir/vocab.json');
    _loaded = true;
  }

  Future<void> dispose() async {
    if (!_loaded) return;
    await _encoder.close();
    await _decoder.close();
    await _embedding.dispose();
    _loaded = false;
  }

  /// 识别 16k 单声道 PCM（-1..1）。串行互斥，避免两个 Session 同时跑爆内存。
  ///
  /// [onPartial] 是**流式出字**回调：每解出一个 token 就把当前已解码的文本推出去。
  /// 为什么需要它：解码本身就是 0.28s/token、一句话要 5s+，等到全部解完才上屏，
  /// 用户面对的是十几秒空白。边解边显示，第一个字约 1.5s 就出现，总耗时不变但
  /// 等待感完全不同。
  Future<AsrResult> transcribe(
    Float32List pcm16k, {
    int maxTokens = 96,
    void Function(String text, int tokens)? onPartial,
  }) async {
    if (!_loaded) throw StateError('ASR engine not loaded');
    if (_busy) throw StateError('ASR engine busy');
    _busy = true;
    final sw = Stopwatch()..start();
    void trace(String tag) {
      if (verbose) debugPrint('[ASR] $tag ${sw.elapsedMilliseconds}ms');
    }
    Map<String, OrtValue> present = {};
    try {
      // 1) mel → encoder
      final mel = _dynEncoder ? null : _mel.compute(pcm16k);
      final trimmed = _dynEncoder ? _mel.computeTrimmed(pcm16k) : null;
      trace('mel');
      final frames = trimmed?.frames ?? WhisperMel.maxFrames;
      final melValue = await OrtValue.fromList(
          trimmed?.mel ?? mel!, [1, WhisperMel.nMels, frames]);
      final encOut = await _encoder.run({'mel': melValue});
      await melValue.dispose();
      // 动态图的输出是 [1,L,1024]（多一个 batch 维），fixed 图是 [390,1024]，
      // 名字也不同；下面按扁平长度取 token 数，两种形状都能吃。
      final audioValue = encOut[_dynEncoder ? 'embeds' : 'audio_embeds']!;
      final audioRaw = await audioValue.asFlattenedList();
      await audioValue.dispose();
      final audioFlat = audioRaw is Float32List
          ? audioRaw
          : Float32List.fromList(audioRaw.map((e) => (e as num).toDouble()).toList());
      final audioTokens = audioFlat.length ~/ 1024;
      trace('encoder');

      // 2) 拼 inputs_embeds：prompt 文本 token 查表，音频占位展开成 N 个向量
      final seq = <Float32List>[];
      for (final id in _promptIds) {
        if (id == _audioPad) {
          for (var t = 0; t < audioTokens; t++) {
            seq.add(Float32List.sublistView(audioFlat, t * 1024, (t + 1) * 1024));
          }
        } else {
          seq.add(await _embedding.lookup(id));
        }
      }
      final s = seq.length;
      final embeds = Float32List(s * 1024);
      for (var i = 0; i < s; i++) {
        embeds.setRange(i * 1024, (i + 1) * 1024, seq[i]);
      }

      // 3) 因果掩码 prefill
      final mask = Float32List(s * s);
      for (var i = 0; i < s; i++) {
        for (var j = i + 1; j < s; j++) {
          mask[i * s + j] = double.negativeInfinity;
        }
      }
      final pos = Int64List(s);
      for (var i = 0; i < s; i++) {
        pos[i] = i;
      }

      for (var l = 0; l < _nLayers; l++) {
        present['past_key_$l'] = await OrtValue.fromList(Float32List(0), [1, _nKvHeads, 0, _headDim]);
        present['past_value_$l'] = await OrtValue.fromList(Float32List(0), [1, _nKvHeads, 0, _headDim]);
      }
      final prefill = <String, OrtValue>{
        'inputs_embeds': await OrtValue.fromList(embeds, [1, s, 1024]),
        'position_ids': await OrtValue.fromList(pos, [1, s]),
        'attn_mask': await OrtValue.fromList(mask, [1, 1, s, s]),
        ...present,
      };
      var out = await _decoder.run(prefill);
      await _releaseValues(prefill.values); // 输入喂完即可放，present 由 out 接管
      var next = await _takeToken(out);
      present = _presentOf(out);
      trace('prefill s=$s');

      // 4) 自回归
      final outIds = <int>[];
      var curLen = s;
      for (var step = 0; step < maxTokens; step++) {
        if (next == _imEnd) break;
        outIds.add(next);

        if (onPartial != null) {
          // 回调跑在推理循环里，抛异常会把整次识别炸掉（UI 正在 dispose 之类），
          // 所以吞掉——流式只是体验增强，不能反过来影响结果。
          try {
            final partial = _bodyText(outIds);
            if (partial.isNotEmpty) onPartial(partial, outIds.length);
          } catch (_) {}
        }

        final e = await _embedding.lookup(next);
        final p = Int64List(1)..[0] = curLen;
        final feeds = <String, OrtValue>{
          'inputs_embeds': await OrtValue.fromList(e, [1, 1, 1024]),
          'position_ids': await OrtValue.fromList(p, [1, 1]),
          'attn_mask': await OrtValue.fromList(Float32List(curLen + 1), [1, 1, 1, curLen + 1]),
        };
        final prev = present;
        out = await _decoder.run({...feeds, ...prev});
        // 上一轮 KV 已被本次推理读走，立刻释放：每步 92MB，攒两轮就爆。
        await _releaseValues(prev.values);
        await _releaseValues(feeds.values);
        next = await _takeToken(out);
        present = _presentOf(out);
        curLen++;
      }

      trace('decode ${outIds.length}tok');
      // 5) 解析 `language X<asr_text>正文`，只取正文
      final text = _bodyText(outIds, fallbackAll: true);

      return AsrResult(
        text: text,
        tokens: outIds.length,
        elapsed: sw.elapsed,
      );
    } finally {
      await _releaseValues(present.values);
      _busy = false;
    }
  }

  /// 从 token 序列里取出正文：跳过 `language X` 与 `<asr_text>` 标记。
  ///
  /// [fallbackAll] 为 true 时，标记还没出现就退回「把全部 token 当正文解码」
  /// （最终结果用，保持原有行为）；流式回调用 false —— 此时全是控制 token，
  /// 推出去只会在屏幕上闪一堆乱码。
  String _bodyText(List<int> outIds, {bool fallbackAll = false}) {
    final start = outIds.indexOf(_asrText);
    if (start < 0) {
      return fallbackAll
          ? _bpe.decode(outIds, skip: {_imEnd, _language}).trim()
          : '';
    }
    return _bpe.decode(outIds.sublist(start + 1), skip: {_imEnd, _language}).trim();
  }

  /// 取本次推理的贪心 token。图里 ArgMax 已算好，回传的只有一个 int64。
  Future<int> _takeToken(Map<String, OrtValue> out) async {
    final v = out['token_id']!;
    final list = await v.asFlattenedList();
    await v.dispose();
    out.remove('token_id');
    return (list.first as num).toInt();
  }

  Map<String, OrtValue> _presentOf(Map<String, OrtValue> out) {
    final present = <String, OrtValue>{};
    for (var l = 0; l < _nLayers; l++) {
      present['past_key_$l'] = out['present_key_$l']!;
      present['past_value_$l'] = out['present_value_$l']!;
    }
    return present;
  }

  static Future<void> _releaseValues(Iterable<OrtValue> values) async {
    for (final v in values) {
      try {
        await v.dispose();
      } catch (_) {
        // 已经释放过或非托管张量：忽略，不影响推理结果。
      }
    }
  }
}

class AsrResult {
  final String text;
  final int tokens;
  final Duration elapsed;

  const AsrResult({required this.text, required this.tokens, required this.elapsed});

  bool get isEmpty => text.isEmpty;
}
