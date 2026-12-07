import 'dart:io';
import 'dart:math' as math;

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

  /// 强制语种表：界面语种 code → `language` 之后那一个 token 的 id。
  ///
  /// 来源是模型自带 `config.json` 的 `support_languages`（30 种）与
  /// `vocab.json` 里 `ĠXxx` 单 token 的交集，逐条反查验证过，
  /// 不是凭印象写的 —— 写错一个，模型会输出另一种语言或直接退化成乱码。
  ///
  /// 故意不收录的两个：
  /// - `Cantonese`：词表里拆成 `ĠCanton` + `ese` 两个 token，且界面 59 种里没有粤语；
  /// - `Macedonian`：同样不是单 token，界面虽有 `mk`，但强行拼多 token 语种名
  ///   收益极小（认错概率本来就低），宁可留给自动 LID。
  ///
  /// 表里没有的 code（如 `af` / `uk` / `ta`）一律不下发语言提示，走模型自己的 LID ——
  /// 强行指定一个它没训过的语种，比不指定更糟。
  static const Map<String, int> _langToken = {
    'zh': 8453, // ĠChinese
    'en': 6364, // ĠEnglish
    'ja': 10769, // ĠJapanese
    'ko': 16134, // ĠKorean
    'fr': 8585, // ĠFrench
    'de': 5938, // ĠGerman
    'es': 15154, // ĠSpanish
    'pt': 42188, // ĠPortuguese
    'it': 14811, // ĠItalian
    'ru': 8522, // ĠRussian
    'ar': 34117, // ĠArabic
    'th': 26392, // ĠThai
    'vi': 48477, // ĠVietnamese
    'id': 58829, // ĠIndonesian
    'hi': 43980, // ĠHindi
    'tr': 23734, // ĠTurkish
    'nl': 23234, // ĠDutch
    'ms': 79140, // ĠMalay
    'sv': 30109, // ĠSwedish
    'da': 43680, // ĠDanish
    'fi': 57853, // ĠFinnish
    'pl': 31984, // ĠPolish
    'cs': 33150, // ĠCzech
    'tl': 62417, // ĠFilipino
    'fa': 49861, // ĠPersian
    'el': 17860, // ĠGreek
    'ro': 73597, // ĠRomanian
    'hu': 56769, // ĠHungarian
  };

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
  ///
  /// 用编译期开关而不是写死 true/false：`--dart-define=ASR_VERBOSE=true` 打开，
  /// 默认 false 时它是编译期常量，整段 trace 会被 AOT 直接消掉，release 包
  /// 一个字节的耗时开销都没有。测性能时开一次即可，不用改源码再改回来。
  static const bool verbose = bool.fromEnvironment('ASR_VERBOSE');

  /// 会话参数（真机调优用）。null = 交给 ORT 自己决定。
  static int? intraOpThreads;
  static List<OrtProvider>? providers;

  bool get isLoaded => _loaded;
  bool get isBusy => _busy;

  /// 动态长度 encoder 是否可用。老资源包里只有 fixed 版，没有就走回退路径。
  bool _dynEncoder = false;

  /// 懒加载：首次识别才把 750MB+ 的会话建起来，避免拖慢冷启动。
  /// 建会话并读齐旁路资源。
  ///
  /// [trace] 可选：逐个阶段回报耗时（毫秒）。真机上这一步要 5~6 秒，而「慢在哪」
  /// 光看总时长是不知道的 —— 是 184 MB 的 encoder、149 MB 的 embedding，
  /// 还是 tokenizer 的 json 解析？没有分解就只能盲猜。
  Future<void> ensureLoaded(
    String modelDir, {
    void Function(String stage, int ms)? trace,
  }) async {
    if (_loaded) return;
    _ort = OnnxRuntime();
    final opts = () {
      if (intraOpThreads == null && providers == null) return null;
      return OrtSessionOptions(intraOpNumThreads: intraOpThreads, providers: providers);
    }();
    final sw = Stopwatch()..start();
    // 动态长度版优先：mel 只算真实帧数，30s 音频的 encoder 从 16.7s 掉到个位数。
    // 老包里没这个文件，自动回退到 fixed（仍按 30 秒算，但至少能跑）。
    final dynPath = '$modelDir/asr_encoder_dyn_int8.onnx';
    _dynEncoder = await File(dynPath).exists();
    trace?.call('probe', sw.elapsedMilliseconds);
    sw.reset();
    _encoder = await _ort.createSession(
        _dynEncoder ? dynPath : '$modelDir/asr_encoder_fixed_int8.onnx',
        options: opts);
    trace?.call('encoder', sw.elapsedMilliseconds);
    sw.reset();
    _decoder = await _ort.createSession('$modelDir/asr_decoder_int8.onnx', options: opts);
    trace?.call('decoder', sw.elapsedMilliseconds);
    sw.reset();
    _mel = WhisperMel();
    _embedding = await TokenEmbedding.load('$modelDir/token_embedding.bin');
    trace?.call('embedding', sw.elapsedMilliseconds);
    sw.reset();
    _bpe = BpeDecoder.fromFiles('$modelDir/vocab.json');
    trace?.call('bpe', sw.elapsedMilliseconds);
    _loaded = true;
  }

  Future<void> dispose() async {
    if (!_loaded) return;
    await _encoder.close();
    await _decoder.close();
    await _embedding.dispose();
    _loaded = false;
  }

  /// 用一段假音频跑一次**极短**的完整推理，把「首次」成本提前付掉。
  ///
  /// 为什么必须做：[ensureLoaded] 只建 session，不跑图。ORT 的首次 `run` 还要
  /// 额外付出四笔一次性开销 —— 算子 kernel 初始化（int8 量化算子尤其贵）、
  /// 内存池首次分配、750MB 权重页首次触碰、CPU 从低频升到大核。这四笔如果不
  /// 预热，全部记在用户说的**第一句话**上，真机表现就是「第一句明显慢，
  /// 第二句起就正常」。
  ///
  /// [maxTokens] 取很小：预热只要走通 prefill 和几步自回归，不需要解出完整文本。
  Future<void> warmUpInference({int maxTokens = 4}) async {
    if (!_loaded) return;
    final sw = Stopwatch()..start();
    await transcribe(_warmPcm(), maxTokens: maxTokens);
    // 真机上开 verbose 就能看到预热带走了多少时间 —— 这直接等于「首句省下多少」。
    if (verbose) debugPrint('[ASR] 预热完成 ${sw.elapsedMilliseconds}ms');
  }

  /// 1.5 秒 / 16k 的低幅双音信号。
  ///
  /// 不能用全零：mel 会对 `log(0)` 出 -inf，而且全静音可能被裁成极少帧，
  /// 预热就只热了个壳。低幅正弦（约 -34 dBFS）足够被当成有声，帧数也够
  /// encoder 真正跑一遍。加个谐波是让能量分布别太窄，更接近人声的频谱形状。
  static Float32List _warmPcm() {
    const int n = 16000 * 3 ~/ 2;
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / 16000.0;
      pcm[i] = 0.02 * math.sin(2 * math.pi * 440 * t) +
          0.01 * math.sin(2 * math.pi * 1200 * t);
    }
    return pcm;
  }

  /// 仅供测试：检查预热信号本身的形状（长度 / 幅度 / 是否全零）。
  @visibleForTesting
  static Float32List debugWarmPcm() => _warmPcm();

  /// 该界面语种 code 能不能被强制。null = 表里没有，交给模型自动 LID。
  static int? languageTokenOf(String? code) {
    if (code == null) return null;
    final c = code.trim().toLowerCase();
    if (c.isEmpty) return null;
    return _langToken[c];
  }

  /// 本次识别真正使用的 prompt。
  ///
  /// 强制语种的做法不是「事后过滤」，而是**把 `language X<asr_text>` 直接预填到
  /// assistant 前缀尾部**：模型的下一个 token 就是正文的第一个 token，它连
  /// 「先猜语言」这一步都没有机会做。这是唯一能保证「说泰语也一定出英语」的位置 ——
  /// 只要 `language X` 还是模型自己生成的，就有猜错的可能。
  static List<int> _promptFor(int? langToken) {
    if (langToken == null) return _promptIds;
    return [..._promptIds, _language, langToken, _asrText];
  }

  /// 仅供测试：核对强制语种时拼出来的 prompt 序列。
  @visibleForTesting
  static List<int> debugPromptIds({String? srcLang}) =>
      _promptFor(languageTokenOf(srcLang));

  /// 仅供测试：`language` / `<asr_text>` 两个控制 token 的 id。
  @visibleForTesting
  static const int debugLanguageId = _language;
  @visibleForTesting
  static const int debugAsrTextId = _asrText;

  /// 识别 16k 单声道 PCM（-1..1）。串行互斥，避免两个 Session 同时跑爆内存。
  ///
  /// [srcLang] 是界面选定的「源语种」code（`zh` / `en` / `th` …）。给了且表里认，
  /// 就**强制**按这个语种出字：把 `language X<asr_text>` 预填进 assistant 前缀，
  /// 模型无从改口。不给或认不出，退回模型自带 LID（原行为）。
  ///
  /// [onPartial] 是**流式出字**回调：每解出一个 token 就把当前已解码的文本推出去。
  /// 为什么需要它：解码本身就是 0.28s/token、一句话要 5s+，等到全部解完才上屏，
  /// 用户面对的是十几秒空白。边解边显示，第一个字约 1.5s 就出现，总耗时不变但
  /// 等待感完全不同。
  Future<AsrResult> transcribe(
    Float32List pcm16k, {
    int maxTokens = 96,
    String? srcLang,
    void Function(String text, int tokens)? onPartial,
  }) async {
    if (!_loaded) throw StateError('ASR engine not loaded');
    if (_busy) throw StateError('ASR engine busy');
    final langToken = languageTokenOf(srcLang);
    final forced = langToken != null;
    _busy = true;
    final sw = Stopwatch()..start();
    void trace(String tag) {
      if (verbose) debugPrint('[ASR] $tag ${sw.elapsedMilliseconds}ms');
    }
    Map<String, OrtValue> present = {};
    try {
      // 音频长度是算「速度比」的分母：只有 token 数没有秒数，就判断不了
      // 「识别 1 秒语音要几秒」，也就没法回答「边说边识别跟不跟得上」。
      if (verbose) {
        final secs = pcm16k.length / WhisperMel.sampleRate;
        debugPrint('[ASR] 音频 ${secs.toStringAsFixed(2)}s (${pcm16k.length} 样本)');
      }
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
      final promptIds = _promptFor(langToken);
      final seq = <Float32List>[];
      for (final id in promptIds) {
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
            final partial = _bodyText(outIds, forced: forced);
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
      final text = _bodyText(outIds, fallbackAll: true, forced: forced);
      if (verbose) debugPrint('[ASR] 语种=${srcLang ?? 'auto'}${forced ? '（强制）' : ''}');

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
  ///
  /// [forced] 为 true 表示 `language X<asr_text>` 已经预填进 prompt，生成的第一个
  /// token 就是正文，直接整段解码即可。仍留一道 `indexOf(_asrText)` 的兜底：
  /// 万一模型自己又吐了一遍 `language Y<asr_text>`，也能把前缀切掉而不是把
  /// 「language Thai」念到屏幕上。
  String _bodyText(List<int> outIds, {bool fallbackAll = false, bool forced = false}) {
    final start = outIds.indexOf(_asrText);
    if (forced) {
      final body = start < 0 ? outIds : outIds.sublist(start + 1);
      return _bpe.decode(body, skip: {_imEnd, _language}).trim();
    }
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
