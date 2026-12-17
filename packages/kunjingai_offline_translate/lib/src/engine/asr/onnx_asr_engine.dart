import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'bpe_decoder.dart';
import 'asr_rerank.dart';
import 'token_embedding.dart';
import 'whisper_mel.dart';
import '../../core/diag.dart';
import '../../core/infer_gate.dart';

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
  static const int _system = 8948;
  static const int _user = 872;
  static const int _assistant = 77091;
  static const int _nl = 198;
  static const List<int> _promptIds = [
    _imStart,
    8948,
    198,
    _imEnd,
    198,
    _imStart,
    872,
    198,
    _audioStart,
    _audioPad,
    _audioEnd,
    _imEnd,
    198,
    _imStart,
    77091,
    198,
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

  // 这几个**必须是可重新赋值的 `late`，不能是 `late final`**：ASR 会话现在会被
  // 主动卸载（给 Qwen3 MT 让内存，见 AsrService.unload），下次进语音页要走
  // `ensureLoaded` 重建。`late final` 第二次赋值会抛
  // `LateInitializationError: Field '_ort' has already been initialized`
  // —— 而且它发生在 try 里、被上层当成「包坏了」，界面上表现为「下了也没用、
  // 一直提示资源包不完整」（12-08 真机就是这么卡住的）。
  late OnnxRuntime _ort;
  late OrtSession _encoder;
  late OrtSession _decoder;

  /// 会话**单独**的「已建好」标记。
  ///
  /// 不能只看 [_loaded]：它是「整套都齐了」的结论，而加载中途抛异常时它为 false，
  /// 会话却已经建好 —— 那种状态下再加载一次就会把旧会话的引用覆盖掉，泄漏 660 MB。
  bool _encoderReady = false;
  bool _decoderReady = false;
  bool _embeddingReady = false;
  late WhisperMel _mel;
  late TokenEmbedding _embedding;
  late BpeDecoder _bpe;

  /// 当前 decoder 会话是否带 `bias` 输入（热词 logit 加权图）。
  bool _biasDecoder = false;

  /// 当前 decoder 图是否带 `top_ids` / `top_scores` 输出（方案 A 用）。
  ///
  /// 图是在 bias 图尾部加 `LogSoftmax + TopK(4)` 得到的补丁图，权重仍外置在
  /// 设备原有的 `asr_decoder_int8.onnx.data`，不动 739MB 资源包。
  bool _topkDecoder = false;

  /// 方案 A：先贪心解，遇到低 margin 可疑位置时用 top-2~3 候选做单路重解，
  /// 按长度归一化对数概率择优。
  ///
  /// 12-16 真机核对：minGain=0.05 的 1h 集 12 次采用（4 对 / 3 错 / 5 平），
  /// 净 +0.11pt——未达 0.5pt 门槛，但用户决定按实测字准 87.13% 的 8158 配置
  /// 发版（方案 A 开、minGain=0.05）。`--dart-define=ASR_NO_PLAN_A=true` 可关。
  static const bool planARerankEnabled = !bool.fromEnvironment('ASR_NO_PLAN_A');

  /// 可疑位置阈值：top1 - top2 对数概率差低于它才触发重解。
  ///
  /// 初值 0.35（概率比约 1.42）；真机跑完后按「可疑率 / 命中收益」再调。
  static const double planAMarginThreshold = 0.35;

  /// 单个可疑位置最多补跑的替代候选数（从 top2 起）。
  static const int planAMaxCandidates = 2;

  /// 替代句平均分要比当前句高出多少才采用。
  ///
  /// 12-16 触发级核对：8157 的 11 次采用里 2 对 / 3 错 / 6 平，错的三次
  /// 平均分只高 0.003~0.05（多为同音异形或把句子改长），真改对的《望情水》
  /// 高 0.086。1h 集（8158）验证：12 次采用 4 对 / 3 错 / 5 平、净 +0.11pt，
  /// 仍不达门槛，故方案 A 默认关；门槛值仅对显式开启的实验有效。
  static const double planAMinGain = 0.05;

  /// bias 向量缓存：key=0 全零，key=(热词下标<<4)|前缀长度 表示该步给下一个 token 加权。
  /// OrtValue 跨步复用，闭会话时统一释放。
  final Map<int, OrtValue> _biasCache = <int, OrtValue>{};

  bool _loaded = false;
  bool _busy = false;

  // ── 上下文接力（12-14）────────────────────────────────────────────────
  //
  // 一句话的识别结果里，模型对同音字/专名的判断是**孤立**的：这一段的音频只
  // 有 2~6 秒，`防御 / 翻译`、人名、地名这几个候选在当前音频里都说得通。而会议
  // 场景真正强得多的信号是「上一句刚说了什么」，代价却几乎为零。

  /// 是否启用上下文接力。发布默认开；`--dart-define=ASR_NO_CONTEXT=true` 可整段关掉。
  ///
  /// 为什么给开关：它会改变 prompt 长度和模型的输出分布，是**唯一一处会让
  /// 「同一段音频识别出不同结果」的改动**。真机上一旦发现某类句子变差（复读、
  /// 串语种），第一件事就是关掉它再复测，而不是去怀疑别的改动 —— 有这个开关，
  /// 二分排查才做得下去。
  static bool contextPromptEnabled = !const bool.fromEnvironment(
    'ASR_NO_CONTEXT',
  );

  /// 最多带上一句的多少个 token。
  ///
  /// 取 20：中文一句 8~15 个字大约就是 10~20 个 token，够把用词和主题带过去；
  /// 再多就是白拉长 prefill（每个 token 都要查一次嵌入表），而长段上下文对
  /// 「这一句里某个字听不清」没有更多帮助。
  static const int maxContextTokens = 20;

  /// 上一次**被采纳**的识别结果的正文 token，由调用方通过 [setContext] 写入。
  final List<int> _contextIds = [];

  /// 当前 prompt 里会带多少个历史 token（测试与日志用）。
  int get contextTokens => _contextIds.length;

  /// 记下「上一句的正文 token」，供下一次 [transcribe] 拼进 prompt。
  ///
  /// **为什么是 token 而不是文本**：`vocab.json` 只够解码、编不了码（见
  /// `bpe_decoder.dart` / `qwen_tokenizer.dart` 的注释），把上一句的文本重新
  /// 编码回 token id 这条路走不通。但**生成那串文本的 id 本来就在手里**
  /// （[AsrResult.bodyIds]），原样存下来即可，不需要分词器。
  ///
  /// **由调用方决定存不存**，不在这里自动记：被 [AsrGate] 判死的段（噪声幻觉
  /// 吐出的「嗯」「Thanks for watching」）一旦进了上下文，下一句只会更像幻觉 ——
  /// 而引擎层看不到闸门的结论，只能由调用方在「这句真的上屏了」之后才写。
  void setContext(List<int> bodyIds) {
    _contextIds
      ..clear()
      ..addAll(bodyIds);
  }

  /// 清空上下文：新会话开始、离开语音页、切换语种方向时都要调。
  ///
  /// 不清的后果是**跨会话串味**：上一场会议最后一句的主题会变成下一场第一句的
  /// 先验，而两场之间可能隔了几小时、甚至是完全不同的语言。
  void resetContext() {
    if (_contextIds.isNotEmpty) _contextIds.clear();
  }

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
    // 上一次加载**半途抛异常**时留下的会话：`_loaded` 还是 false，但 encoder /
    // decoder 已经建好了。直接往下走会把字段覆盖掉 —— 引用一丢就再没人 close，
    // 那一份 660 MB 的 decoder 会话永久留在进程里，而且**没有任何日志**。
    //
    // 12-08 语音页「越用越崩」对得上这个形状：单份 ASR 稳态 1061 MB，
    // 崩溃前是 1736 MB（≈ 1061 + 漏掉的 675），加载耗时也从 6.6 s 涨到 16.6 s。
    if (_encoderReady || _decoderReady) {
      await diagLog(
        'asr: 清理半途加载的会话 enc=$_encoderReady dec=$_decoderReady',
        sync: true,
      );
      await _closeSessions();
    }
    _ort = OnnxRuntime();
    final opts = () {
      if (intraOpThreads == null && providers == null) return null;
      return OrtSessionOptions(
        intraOpNumThreads: intraOpThreads,
        providers: providers,
      );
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
      options: opts,
    );
    _encoderReady = true;
    trace?.call('encoder', sw.elapsedMilliseconds);
    sw.reset();
    _biasDecoder = false;
    _topkDecoder = false;
    if (hotwordBiasEnabled || planARerankEnabled) {
      final topkPath = await _ensurePatchGraph(
        modelDir,
        asset: _topkDecoderAsset,
        destName: 'asr_decoder_topk_v1_int8.onnx',
      );
      if (topkPath != null) {
        try {
          _decoder = await _ort.createSession(topkPath, options: opts);
          _biasDecoder = true;
          _topkDecoder = true;
        } catch (e) {
          await diagLog('asr: topk decoder 不可用，回退 ($e)', sync: true);
        }
      }
    }
    if (!_biasDecoder && hotwordBiasEnabled) {
      final biasPath = await _ensurePatchGraph(
        modelDir,
        asset: _biasDecoderAsset,
        destName: 'asr_decoder_bias_v2_int8.onnx',
      );
      if (biasPath != null) {
        try {
          _decoder = await _ort.createSession(biasPath, options: opts);
          _biasDecoder = true;
        } catch (e) {
          // 图不兼容（资源包换版等）时退回原版 decoder，不能因加权让 ASR 起不来。
          await diagLog('asr: bias decoder 不可用，回退原版 ($e)', sync: true);
        }
      }
    }
    if (!_biasDecoder) {
      _decoder = await _ort.createSession(
        '$modelDir/asr_decoder_int8.onnx',
        options: opts,
      );
    }
    _decoderReady = true;
    trace?.call('decoder', sw.elapsedMilliseconds);
    sw.reset();
    _mel = WhisperMel();
    _embedding = await TokenEmbedding.load('$modelDir/token_embedding.bin');
    _embeddingReady = true;
    trace?.call('embedding', sw.elapsedMilliseconds);
    sw.reset();
    _bpe = BpeDecoder.fromFiles('$modelDir/vocab.json');
    trace?.call('bpe', sw.elapsedMilliseconds);
    _loaded = true;
  }

  Future<void> dispose() async {
    if (!_loaded && !_encoderReady && !_decoderReady) return;
    if (_embeddingReady) {
      _embeddingReady = false;
      try {
        await _embedding.dispose();
      } catch (_) {
        // 关不掉也不能挡后面的清理。
      }
    }
    await _closeSessions();
    _loaded = false;
  }

  /// 关掉已建好的会话并把标记归零。**幂等**：没建就什么都不做。
  ///
  /// `close()` 是否真的把内存还给系统，取决于 ORT 内部；实测（12-08 自检）
  /// 单份 ASR 卸载后 footprint 从 1061 MB 掉到 175 MB，说明这条路是通的 ——
  /// 前提是**必须调到它**，这正是 [_encoderReady]/[_decoderReady] 存在的理由。
  /// 把打进包里的 decoder 补丁图落到模型目录（与外部权重 .data 同目录，
  /// 图里的 external_data 引用是相对文件名 `asr_decoder_int8.onnx.data`，
  /// 所以 ORT 按模型文件所在目录能找到 372MB 权重，不用重下资源包）。
  ///
  /// 文件名带版本（bias 图 v2、topk 图 v1）：App 升级换图时改版本号即可覆盖旧图，
  /// 已存在就不重复写。
  Future<String?> _ensurePatchGraph(
    String modelDir, {
    required String asset,
    required String destName,
  }) async {
    try {
      final dest = File('$modelDir/$destName');
      if (await dest.exists() && await dest.length() > 800000) {
        return dest.path;
      }
      final data = await rootBundle.load(asset);
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      await dest.writeAsBytes(bytes, flush: true);
      return dest.path;
    } catch (_) {
      return null;
    }
  }

  /// 取本步的 bias 向量（按已生成 token 末尾决定是否加权；缓存复用）。
  ///
  /// 只在强制中文时生效：热词全是中文，其它语种走全零向量避免误抬。
  Future<OrtValue> _biasFor(List<int> outIds, bool zhForced) async {
    int key = 0;
    if (hotwordBiasEnabled && zhForced && outIds.isNotEmpty) {
      final nxt = hotwordBiasNext(outIds);
      if (nxt >= 0) {
        // 找到命中的前缀长度，编码成稳定 key
        for (var w = 0; w < _weightedHotwordTokens.length; w++) {
          final toks = _weightedHotwordTokens[w];
          for (var n = 1; n < toks.length; n++) {
            if (toks[n] != nxt) continue;
            if (outIds.length < n) continue;
            var ok = true;
            for (var i = 0; i < n; i++) {
              if (outIds[outIds.length - n + i] != toks[i]) {
                ok = false;
                break;
              }
            }
            if (ok) key = (w << 4) | n;
          }
        }
      }
    }
    final hit = _biasCache[key];
    if (hit != null) return hit;
    final vec = Float32List(_vocabSize);
    if (key != 0) {
      final toks = _weightedHotwordTokens[key >> 4];
      vec[toks[key & 15]] = hotwordBiasBoost;
    }
    final ov = await OrtValue.fromList(vec, <int>[1, 1, _vocabSize]);
    _biasCache[key] = ov;
    return ov;
  }

  Future<void> _closeSessions() async {
    for (final v in _biasCache.values) {
      try {
        await v.dispose();
      } catch (_) {}
    }
    _biasCache.clear();
    _biasDecoder = false;
    _topkDecoder = false;
    if (_encoderReady) {
      _encoderReady = false;
      try {
        await _encoder.close();
      } catch (_) {
        // 关不掉也不能挡后面的清理。
      }
    }
    if (_decoderReady) {
      _decoderReady = false;
      try {
        await _decoder.close();
      } catch (_) {
        // 同上。
      }
    }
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
      pcm[i] =
          0.02 * math.sin(2 * math.pi * 440 * t) +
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
  ///
  /// [contextIds] 是**上一句的正文 token**（12-14 加的上下文接力）：插在
  /// assistant 头之后、`language X` 之前，等价于 Whisper 的 `<|startofprev|>`
  /// 槽位 —— 模型在这串 token 之后预测 `<asr_text>` 后面的第一个字，上一句的
  /// 用词就变成了一次软先验。为什么有用：`防御 / 翻译`、人名、专名这类同音字，
  /// 只靠这一段的音频永远在几个候选之间摇摆，而「上一句刚说过什么」是免费的
  /// 强约束。
  ///
  /// **只在强制语种时插**：语种没强制的路径（表里没有的 code）prompt 结尾是
  /// assistant 头，模型要先自己吐 `language Y<asr_text>`。这时插上下文会把
  /// 「该先吐 header」这条结构打乱，模型很可能直接接着正文往下写 → 整段被
  /// 当成正文，屏幕上出现上一句的复读。
  /// 业务热词（Qwen 分词器预编码，只对中文强制语种生效）。
  ///
  /// 原文：热词：译了么、同传听译、面对面、翻译、会议、文字、拍照、鼎合丰、
  /// 坤靖、鼎峥、用维、雅乐、AWEI、AI、天气、深圳、中文、英语。
  ///
  /// 12-16 实测 prompt 侧改词表容易招来复读/漏句（8144 追加说明句被整句复读，
  /// 8145 表内重复 3 次漏出半段词表），所以词表保持干净；单字加权交给
  /// decoder 的 logit bias（见 [_weightedHotwordTokens]）。
  ///
  /// 不运行时编码：ASR 资源包只有 vocab.json（只能解码），没有 tokenizer.json；
  /// 这 52 个 id 离线算好后固定写入，零启动开销。改词表需重新生成（分词器用
  /// `tool/dev_source/real/mt/qwen3-0.6b-int8/1.0.0/tokenizer.json`）。
  static const List<int> _hotwordIds = <int>[
    99259,
    99689,
    5122,
    102610,
    34187,
    81596,
    5373,
    40916,
    70074,
    49187,
    102610,
    5373,
    110991,
    5373,
    105395,
    5373,
    99903,
    5373,
    87335,
    5373,
    106349,
    5373,
    104737,
    39762,
    99638,
    5373,
    102954,
    105926,
    5373,
    104737,
    118114,
    5373,
    11622,
    99479,
    5373,
    71025,
    99350,
    5373,
    32,
    12457,
    40,
    5373,
    15469,
    5373,
    104307,
    5373,
    101119,
    5373,
    104811,
    5373,
    104105,
    1773,
  ];

  /// 仅供测试：热词注入的 token 数（中文 prompt 相对空 system 的增量）。
  @visibleForTesting
  static int get debugHotwordTokenCount => _hotwordIds.length;

  /// 加权热词（decoder logit bias，只在强制中文时生效）。
  ///
  /// 目前只有「鼎合丰」：8143/8144 在 prompt 里怎么摆都仍被读成「鼎和丰 / 鼎和锋」，
  /// 属于同音字选择错（声学上没有区别）。用 token 条件偏置精确压：
  /// 已经生成「鼎」→ 下一步给「合」加 logit；已生成「鼎合」→ 下一步给「丰」加 logit。
  /// 这样只在词内生效，不会把全句所有「合」「丰」都抬高。
  ///
  /// 12-16 晚按用户要求扩到 7 个高频业务词（token id 用同一个 tokenizer.json
  /// 离线算出，与 prompt 词表一致）：鼎合丰 / 译了么 / 坤靖 / 雅乐 / 用维 /
  /// AWEI / 同传听译。只挑 ≥2 token 且首 token 互不冲突的词——现有
  /// [hotwordBiasNext]/`_biasFor` 用「(词下标<<4)|前缀长度」做 key，同首字的
  /// 两个词会互相覆盖（所以不再加「鼎峥」，避免抢掉「鼎合丰」的「鼎→合」）。
  /// 缓存最多 12 个 bias 向量（每个 151936 float ≈ 0.6MB，合计约 7MB）。
  static const List<List<int>> _weightedHotwordTokens = <List<int>>[
    <int>[104737, 39762, 99638], // 鼎合丰
    <int>[102610, 34187, 81596], // 译了么
    <int>[102954, 105926], // 坤靖
    <int>[71025, 99350], // 雅乐
    <int>[11622, 99479], // 用维
    <int>[32, 12457, 40], // AWEI
    <int>[40916, 41683, 49187, 102610], // 同传听译
  ];
  static const int _vocabSize = 151936;
  static const double hotwordBiasBoost = 4.0;

  /// 加权开关（A/B 用；默认开）。
  /// 关掉时不加载 bias 图、不喂 bias 输入，走原版 decoder。
  static const bool hotwordBiasEnabled = !bool.fromEnvironment(
    'ASR_NO_HOTWORD_BIAS',
  );

  /// 当前已生成 token 末尾命中某加权热词的前缀 → 下一步应抬高的 token id；
  /// 没命中返回 -1。只匹配长度 1..len-1 的前缀（首 token 靠正常解码，不全局抬）。
  static int hotwordBiasNext(List<int> outIds) {
    for (final toks in _weightedHotwordTokens) {
      for (var n = toks.length - 1; n >= 1; n--) {
        if (outIds.length < n) continue;
        var ok = true;
        for (var i = 0; i < n; i++) {
          if (outIds[outIds.length - n + i] != toks[i]) {
            ok = false;
            break;
          }
        }
        if (ok) return toks[n];
      }
    }
    return -1;
  }

  /// 仅供测试：加权判据（命中前缀时返回应抬高的 token id）。
  @visibleForTesting
  static int debugHotwordBiasNext(List<int> outIds) => hotwordBiasNext(outIds);
  @visibleForTesting
  static const List<int> debugWeightedHotwordTokens = <int>[
    104737,
    39762,
    99638,
  ];

  static const String _biasDecoderAsset =
      'packages/kunjingai_offline_translate/assets/asr_bias/asr_decoder_bias_int8.onnx';

  /// bias 图 + LogSoftmax + TopK(4) 的补丁图（方案 A 用，907KB）。
  static const String _topkDecoderAsset =
      'packages/kunjingai_offline_translate/assets/asr_bias/asr_decoder_topk_int8.onnx';

  /// 方案 A 找可疑位置时要跳过的控制 token。
  static const Set<int> _planASkipTokens = <int>{
    _imStart,
    _imEnd,
    _audioStart,
    _audioEnd,
    _audioPad,
    _asrText,
    _language,
    _system,
    _user,
    _assistant,
    _nl,
  };

  /// 热词注入开关（A/B 用；发布默认开）。
  static bool hotwordPromptEnabled = !const bool.fromEnvironment(
    'ASR_NO_HOTWORD',
  );

  static const int _zhToken = 8453;

  /// 热词原文（与 [_hotwordIds] 一致，用于复读兜底检测）。
  static const List<String> _hotwordWords = <String>[
    '译了么',
    '同传听译',
    '同声听译', // 12-17 用户截图：模型把词表读成「同声听译」，旧表漏这个变体
    '面对面',
    '翻译',
    '会议',
    '文字',
    '拍照',
    '鼎合丰',
    '坤靖',
    '鼎峥',
    '用维',
    '雅乐',
    'AWEI',
    'AI',
    '天气',
    '深圳',
    '中文',
    '英语',
    '方案',
  ];

  static List<int> _promptFor(int? langToken, {List<int>? contextIds}) {
    if (langToken == null) return _promptIds;
    final ctx = contextIds == null || contextIds.isEmpty
        ? const <int>[]
        : contextIds;
    final hot = (hotwordPromptEnabled && langToken == _zhToken)
        ? _hotwordIds
        : const <int>[];
    if (hot.isEmpty) {
      return [..._promptIds, ...ctx, _language, langToken, _asrText];
    }
    // 热词走 system 消息（Qwen3-ASR 官方的 context 通道），**不能**放在 assistant
    // 前缀里：8140 实测放在 `language X` 前面时（紧挨 `<asr_text>`），模型会把
    // 「热词：译了么、…」当成上文续写，157 句里有 2 个短段直接把整张词表当识别
    // 结果吐出来（52tok / 6.4s，还白烧推理时间）。放 system 后输出从干净的
    // `language Chinese<asr_text>` 开始，更没有可续写的文本。
    return [
      _imStart,
      _system,
      _nl,
      ...hot,
      _imEnd,
      _nl,
      _imStart,
      _user,
      _nl,
      _audioStart,
      _audioPad,
      _audioEnd,
      _imEnd,
      _nl,
      _imStart,
      _assistant,
      _nl,
      ...ctx,
      _language,
      langToken,
      _asrText,
    ];
  }

  /// P0 文本级专名纠偏（12-16）：从 1h 集标准答案/识别结果对齐挖出的高频
  /// 同音错词对 + 产品名。只放**整词/短语**规则，不放单字替换（「她/他」
  /// 「这/着」在无语言模型时没法判上下文，改了反而添乱）。
  ///
  /// 只在强制中文的最终文本上跑一次，不动流式 partial、不动 token 序列，
  /// 因此不影响上下文接力与复读判据。`ASR_NO_TEXT_CORRECT=true` 可关。
  static const bool textCorrectionEnabled =
      !bool.fromEnvironment('ASR_NO_TEXT_CORRECT');
  static const Map<String, String> _textCorrections = <String, String>{
    '你了么': '译了么', // 首字被换掉，词内偏置够不着
    '打开译文门': '打开译了么',
    '打开译文本': '打开译了么',
    '德克是': '德克士',
    '望京水': '忘情水',
    '祝有朋': '苏有朋',
    '德正会馆': '哲正会馆',
    '德政会馆': '哲正会馆',
    '年调局': '联调局',
    '心不了情': '新不了情',
    '无套屋': '胡桃屋',
    '西格社区': '西葛社区',
    '九季饭馆': '九记饭馆',
    '克林是': '柯林是',
    '春试': '春逝',
    '求赞怎么办': '球赛怎么办',
    '时迁线的乡镇': '石阡县的乡镇',
    '十天线的乡镇': '石阡县的乡镇',
    '魔星灵西门': '摩星岭西门',
    // P2 领域词典补录（12-16 1h 集错词对挖掘）
    '地点暑': '地检署',
    '一迪斯': '伊迪丝',
    '心柔诚': '星游城',
    '火出华伦': '抹除刮痕',
  };

  static String correctAsrText(String text) {
    var out = text;
    for (final entry in _textCorrections.entries) {
      out = out.replaceAll(entry.key, entry.value);
    }
    return out;
  }

  /// 仅供测试。
  @visibleForTesting
  static String debugCorrectText(String text) => correctAsrText(text);

  /// 热词 prompt 复读兜底：一句里出现 ≥6 个热词（正常说话不可能一口气报出
  /// 6 个产品词）或连续 ≥3 个热词原样连写（截短的复读），整句丢弃而不是上屏。
  static bool isHotwordEcho(String text) {
    if (text.isEmpty) return false;
    final n = _hotwordNorm(text);
    if (n.isEmpty) return false;
    // 整句只有一个词表词（去标点后全等）：12-17 17:51 截图，静音/噪声段凭空
    // 吐出「翻译。」→ 翻成 "Translate." 上了屏。噪声里模型偶尔只挑词表里一个
    // 词吐出来，短段判据拦不住（“翻译”只有 2 字、段长又不到 4s）；整句全等
    // 才会命中，「我在用翻译功能」这类正常句子不命中。
    for (final w in _hotwordWords) {
      if (_hotwordNorm(w) == n) return true;
    }
    var hit = 0;
    for (final w in _hotwordWords) {
      if (text.contains(w)) hit++;
    }
    if (hit >= 6) return true;
    if (_isRepeatedHotwordPattern(n)) return true;
    if (_repeatsHotwordWord(n, 3)) return true;
    return _containsHotwordChain(n, 3) || _coversHotwordChain(n, 3);
  }

  /// 同一个热词非重叠出现 ≥ [minCount] 次 → 复读。
  ///
  /// 12-17 17:46 截图：「同声听译了么?」连说十几遍 —— 每次多出的「了么」让
  /// [_coversHotwordChain] 吃不完整句（词表里没有「了么」），词表顺序 3 连
  /// [_containsHotwordChain] 也拼不上；但「同声听译」「译了么」各出现十几次，
  /// 正常一句话不可能把产品名重复三遍。
  static bool _repeatsHotwordWord(String n, int minCount) {
    for (final w in _hotwordWords) {
      final nw = _hotwordNorm(w);
      if (nw.length < 2) continue;
      var count = 0;
      var from = 0;
      while (true) {
        final idx = n.indexOf(nw, from);
        if (idx < 0) break;
        count++;
        if (count >= minCount) return true;
        from = idx + nw.length;
      }
    }
    return false;
  }

  /// 整串是「热词 + 少量残字」的短周期纯重复（至少两轮）。
  ///
  /// 专门拦「同声听译了么」这类：周期 6 字（含热词「同声听译」），整句/流式
  /// 都是 `同声听译了么同声听译了么…`。正常说话不会逐字周期性复读同一短语。
  ///
  /// [partial] 用于流式：第二轮刚对上 1 个字就压住，避免屏幕上先闪出整段；
  /// 整句判定更严，必须至少两轮完整重复（一轮「同声听译了么」是正常问句，不能丢）。
  static bool _isRepeatedHotwordPattern(String n, {bool partial = false}) {
    for (var p = 3; p <= 10 && p < n.length; p++) {
      final head = n.substring(0, p);
      var hasHot = false;
      for (final w in _hotwordWords) {
        final nw = _hotwordNorm(w);
        if (nw.isNotEmpty && head.contains(nw)) {
          hasHot = true;
          break;
        }
      }
      if (!hasHot) continue;
      final need = partial ? p + 1 : p * 2;
      if (n.length < need) continue;
      var ok = true;
      for (var i = p; i < n.length; i++) {
        if (n.codeUnitAt(i) != n.codeUnitAt(i - p)) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
    return false;
  }

  /// 整句几乎全由热词拼成（允许词表用词的不同变体/顺序）→ 词表复读。
  ///
  /// 12-17 用户实测截图「译了么、同声听译、面对面、」：按词表顺序的 3 连
  /// 判据里「同传听译」和「同声听译」不是同一个词，3 连拼不上，整句漏过。
  /// 这里改成从头贪心吃任意热词，要求**整句被吃完**且至少 3 个词——
  /// 正常句「我在用同声听译功能」开头就不是热词，「翻译会议记录」吃到一半
  /// 剩「记录」吃不完，都不会误伤。
  static bool _coversHotwordChain(String n, int minWords) {
    var i = 0;
    var count = 0;
    while (i < n.length) {
      String? hit;
      for (final w in _hotwordWords) {
        final nw = _hotwordNorm(w);
        if (nw.isNotEmpty && n.startsWith(nw, i)) {
          if (hit == null || nw.length > hit.length) hit = nw;
        }
      }
      if (hit == null) return false;
      i += hit.length;
      count++;
    }
    return count >= minWords;
  }

  /// 复读的**流式**判据（09:20 截图 bug：用户没说热词，屏幕上却出现
  /// 「译了么、同传听译、面对面、…」）。
  ///
  /// 模型在静音/短噪声段会拿 system context 续写词表，逐 token 的 `onPartial`
  /// 会先把词表打到屏幕上（6 秒解码期间一直显示），直到最终 `isHotwordEcho`
  /// 把整句丢空——字已经让人看见了。所以 partial 要在刚吐出来时就认出来并清屏。
  ///
  /// 判据比整句版严：normalize 后出现**相邻两个热词**原样连写（按词表顺序），
  /// 或开头是「热词」+词表词。正常一句里只出现一个热词不算；「翻译会议记录」
  /// 这类会暂时不出流式，但最终 <6 词仍正常上屏。
  static bool isHotwordEchoPartial(String text) {
    final n = _hotwordNorm(text);
    if (n.isEmpty) return false;
    // 12-16（用户反馈「热词会一闪出现后马上消失」）：复读是**逐 token 往外吐**的
    // （译 → 译了 → 译了么 → 译了么、同传…），旧判据要等一个完整热词/相邻两词
    // 才命中，中间那一拍（半个热词、两个热词之间的残字）会先被 onPartial 打到
    // 屏幕上。按「整串是否像热词表前缀」从第一个字就压住，终止判据交给整句。
    if (_looksLikeHotwordListPrefix(n)) return true;
    // 12-17 17:46：模型逐字吐「同声听译了么同声听译了么…」——第二轮露头就压住
    if (_isRepeatedHotwordPattern(n, partial: true)) return true;
    if (n.startsWith('热词') &&
        (n.length == 2 ||
            _hotwordWords.any((w) => n.contains(_hotwordNorm(w))))) {
      return true;
    }
    if (_containsHotwordChain(n, 2)) return true;
    // 复读开头常带一个语气词（「呃，同传听译」「嗯，译了么」）：整段几乎只有一个
    // 热词（前面最多 2 个字）时也先按复读压住，等更多字再判也不迟。
    for (final w in _hotwordWords) {
      final nw = _hotwordNorm(w);
      if (nw.isNotEmpty && n.contains(nw) && n.length <= nw.length + 2) {
        return true;
      }
    }
    return false;
  }

  /// 整串是否像「热词表复读」的前缀：可拆成若干个完整热词 + 结尾半个热词
  /// （允许开头最多 2 个语气词/「热词」二字）。正常句子说到词表以外的字就放行。
  static bool _looksLikeHotwordListPrefix(String n) {
    // 「热」/「热词」开头是词表复读最典型的起手式；「热词是什么？」这类正常句
    // 只损失流式 partial，整句判定（isHotwordEcho）仍会正常上屏。
    if ('热词'.startsWith(n) || n.startsWith('热词')) return true;
    const fillers = {
      '呃',
      '嗯',
      '啊',
      '哦',
      '哎',
      '唉',
      '诶',
      '欸',
      '唔',
      '额',
      '噢',
      '喔',
    };
    for (var skip = 0; skip <= 2 && skip < n.length; skip++) {
      // 只允许跳过开头的语气词（「呃，同传听译」）；不能随便丢字，否则「今天」
      // 丢掉「今」后剩「天」= 天气 的前缀，正常句子的 partial 会被压住。
      if (skip > 0 && !fillers.contains(n[skip - 1])) break;
      final s = n.substring(skip);
      if (s.isEmpty) continue;
      var i = 0;
      var consumed = 0;
      while (i < s.length) {
        String? hit;
        for (final w in _hotwordWords) {
          final nw = _hotwordNorm(w);
          if (nw.isNotEmpty && s.startsWith(nw, i)) {
            if (hit == null || nw.length > hit.length) hit = nw;
          }
        }
        if (hit == null) break;
        i += hit.length;
        consumed++;
      }
      if (consumed > 0 && i == s.length) return true; // 只由完整热词组成
      final tail = s.substring(i);
      if (tail.isEmpty) continue;
      // 结尾是某个热词的前缀：正在拼下一个词，先压住
      for (final w in _hotwordWords) {
        final nw = _hotwordNorm(w);
        if (nw.length > tail.length && nw.startsWith(tail)) return true;
      }
    }
    return false;
  }

  static String _hotwordNorm(String s) {
    final b = StringBuffer();
    for (final r in s.toLowerCase().runes) {
      final ok =
          (r >= 0x30 && r <= 0x39) ||
          (r >= 0x61 && r <= 0x7a) ||
          (r >= 0x4e00 && r <= 0x9fff);
      if (ok) b.writeCharCode(r);
    }
    return b.toString();
  }

  static bool _containsHotwordChain(String normText, int minWords) {
    for (var i = 0; i + minWords <= _hotwordWords.length; i++) {
      final chain = _hotwordWords
          .sublist(i, i + minWords)
          .map(_hotwordNorm)
          .join();
      if (normText.contains(chain)) return true;
    }
    return false;
  }

  /// 仅供测试：热词复读兜底判据。
  @visibleForTesting
  static bool debugIsHotwordEcho(String text) => isHotwordEcho(text);
  @visibleForTesting
  static bool debugIsHotwordEchoPartial(String text) =>
      isHotwordEchoPartial(text);

  /// 仅供测试：核对强制语种时拼出来的 prompt 序列。
  @visibleForTesting
  static List<int> debugPromptIds({String? srcLang, List<int>? contextIds}) =>
      _promptFor(languageTokenOf(srcLang), contextIds: contextIds);

  /// 仅供测试：复读前缀摘除（逐 token 全等才算复读）。
  @visibleForTesting
  static List<int> debugStripContextPrefix(List<int> outIds, List<int> ctx) =>
      _stripContextPrefix(outIds, ctx);

  /// 12-16：输出整段与上下文逐 token 全等 —— 必须不带上下文重解一次，才能区分
  /// 「用户真的重复说了同一句」（音频里确实有）和「模型凭 prior 复读」。
  static bool _isFullContextRepeat(List<int> outIds, List<int> ctx) {
    if (ctx.isEmpty || outIds.length != ctx.length) return false;
    for (var i = 0; i < ctx.length; i++) {
      if (outIds[i] != ctx[i]) return false;
    }
    return true;
  }

  /// 仅供测试：上下文全等重解判据。
  @visibleForTesting
  static bool debugIsFullContextRepeat(List<int> outIds, List<int> ctx) =>
      _isFullContextRepeat(outIds, ctx);

  /// 仅供测试：正文 token 的边界（要与 `_bodyText` 完全一致）。
  @visibleForTesting
  static List<int> debugBodyIdsOf(List<int> ids, {required bool forced}) =>
      _bodyIdsOf(ids, forced: forced);

  /// 仅供测试：实例侧「本次实际会带多少历史 token」的判据（含开关与截断）。
  @visibleForTesting
  List<int> debugContextForPrompt({String? srcLang}) =>
      _contextForPrompt(languageTokenOf(srcLang) != null);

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
  /// 单次喂给 encoder 的音频上限（秒）。
  ///
  /// 这个数不是拍脑袋定的：19:14 真机实测，ASR 的 footprint 取决于它**见过的最长
  /// 音频**，而且 arena 涨上去就不还 —— 3 s→1060、6 s→1096、9 s→1151、12 s→1335、
  /// 16 s→1419、22 s→1856 MB。用户讲一句 20 秒的话，ASR 就被撑到 1856，再叠 MT 的
  /// 357 MB 必被 jetsam 杀掉（19:56 那次崩溃现场）。8 秒把上限压在 ~1130 MB，
  /// 代价只是超长句被切成几段分别识别后拼接。
  static const double maxChunkSeconds = 8;

  /// 超长音频先切段再识别。
  ///
  /// 切点落在上限前 1.2 秒内的**最安静**处，而不是硬切 —— 硬切会把一个词劈成两半，
  /// 前后两段各解出半个字，拼起来是错的。这里的「安静」用 20 ms 窗口的能量均值找。
  Future<AsrResult> transcribe(
    Float32List pcm16k, {
    int maxTokens = 96,
    String? srcLang,
    void Function(String text, int tokens)? onPartial,
  }) async {
    if (!_loaded) throw StateError('ASR engine not loaded');
    final cap = (WhisperMel.sampleRate * maxChunkSeconds).round();
    // 每段单独进闸（一段 ≤8 s 音频，解码 ≤3 s）：长音频切成多段时，段与段之间
    // 把线程让给播报合成，否则一句 20 s 的话会把耳机里的声音饿死 10 秒。
    if (pcm16k.length <= cap) {
      return InferGate.instance.run(
        InferGate.asr,
        'asr',
        () => _transcribeCore(
          pcm16k,
          maxTokens: maxTokens,
          srcLang: srcLang,
          onPartial: onPartial,
        ),
      );
    }
    final all = Stopwatch()..start();
    final texts = <String>[];
    var tokens = 0;
    var off = 0;
    while (off < pcm16k.length) {
      var end = math.min(off + cap, pcm16k.length);
      if (end < pcm16k.length) end = _quietCut(pcm16k, off, end, cap);
      final chunk = Float32List.sublistView(pcm16k, off, end);
      final prefix = texts.join();
      final r = await InferGate.instance.run(
        InferGate.asr,
        'asr',
        () => _transcribeCore(
          chunk,
          maxTokens: maxTokens,
          srcLang: srcLang,
          onPartial: onPartial == null
              ? null
              : (t, n) => onPartial(prefix + t, tokens + n),
        ),
      );
      texts.add(r.text);
      tokens += r.tokens;
      off = end;
    }
    return AsrResult(text: texts.join(), tokens: tokens, elapsed: all.elapsed);
  }

  /// 段内峰值归一化：把这一段音频的峰值拉到 [targetPeak]，**只放大、不压缩**。
  ///
  /// 为什么需要（12-14）：`_transcribeCore` 原来把原始 PCM 直接送 mel，全程
  /// 没有任何增益。而听译的主场景是「手机放桌上录对方、自己戴耳机听译文」，
  /// 录音走**机身麦或线麦**而不是耳机麦（见 `rec_config.dart` 的 A2DP 策略）。
  /// 真机日志实测语音帧峰值中位只有 **0.090 / 0.041**（约 −21 / −28 dBFS），
  /// 弱读音节在 mel 上几乎贴着底噪，模型只能靠语言先验猜 —— 表现就是吞字。
  ///
  /// 三条边界，都是刻意的：
  ///   * **只放大不压缩**：`peak >= targetPeak` 原样返回。压缩会削波、引入
  ///     非线性失真，对量化过的 int4 decoder 只会更糟。
  ///   * **`peak < floorPeak` 原样返回**：纯底噪段放大只会更容易骗过闸门，
  ///     让静音段产出更多「嗯」。
  ///   * **增益上限 [maxGain]**（默认 +20 dB）：信噪比已经不够的段，再拉只会
  ///     把噪声一起抬起来。
  ///
  /// ⚠️ **只能作用在「送 mel 的段」上，绝不能回灌 VAD 输入**：VAD 的阈值是
  /// 自适应噪声底攒出来的，喂归一化后的音频等于把「安静环境不许更灵敏」这条
  /// 前提打乱（`vad.dart` 的 `thresholdFloor`）。
  @visibleForTesting
  static Float32List normalizePeakForAsr(
    Float32List pcm, {
    double targetPeak = 0.7, // −3 dBFS
    double floorPeak = 0.01,
    double maxGain = 10.0, // +20 dB
  }) {
    if (pcm.isEmpty) return pcm;
    var peak = 0.0;
    for (final v in pcm) {
      final a = v.abs();
      if (a > peak) peak = a;
    }
    if (peak < floorPeak || peak >= targetPeak) return pcm;
    final gain = math.min(targetPeak / peak, maxGain);
    if (gain <= 1.0) return pcm;
    final out = Float32List(pcm.length);
    for (var i = 0; i < pcm.length; i++) {
      out[i] = pcm[i] * gain;
    }
    return out;
  }

  /// 在 `[end-floor, end)` 里找能量最低的位置，作为切点。
  ///
  /// 找不到（整段都很响，比如连续讲话）就退化成硬切 —— 宁可劈词也不能超上限，
  /// 超过上限的代价是整机被杀。
  static int _quietCut(Float32List pcm, int start, int end, int cap) {
    const win = 320; // 20 ms @16k
    final floor = end - (WhisperMel.sampleRate * 1.2).round();
    if (floor <= start + win) return end;
    var bestAt = end;
    var bestE = double.infinity;
    for (var i = floor; i + win <= end; i += win ~/ 2) {
      var e = 0.0;
      for (var k = i; k < i + win; k++) {
        e += pcm[k] * pcm[k];
      }
      if (e < bestE) {
        bestE = e;
        bestAt = i + win ~/ 2;
      }
    }
    if (bestAt - start < cap ~/ 2) return end; // 切太早不划算
    return bestAt;
  }

  Future<AsrResult> _transcribeCore(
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

    try {
      // 音频长度是算「速度比」的分母：只有 token 数没有秒数，就判断不了
      // 「识别 1 秒语音要几秒」，也就没法回答「边说边识别跟不跟得上」。
      if (verbose) {
        final secs = pcm16k.length / WhisperMel.sampleRate;
        debugPrint(
          '[ASR] 音频 ${secs.toStringAsFixed(2)}s (${pcm16k.length} 样本)',
        );
      }
      // 1) mel → encoder
      //
      // 送 mel 之前先做段内峰值归一（12-14）：远场录音的弱读音节在原始幅度下
      // 几乎贴着底噪，见 [normalizePeakForAsr] 的注释。这一步**只影响送进模型
      // 的这一份副本**，`pcm16k` 本身不动 —— VAD 与 AsrGate 用的仍是原始能量。
      final voicedPcm = normalizePeakForAsr(pcm16k);
      if (verbose && !identical(voicedPcm, pcm16k)) {
        var peak = 0.0;
        for (final v in pcm16k) {
          final a = v.abs();
          if (a > peak) peak = a;
        }
        debugPrint(
          '[ASR] 增益归一 peak ${peak.toStringAsFixed(3)} → ${(peak * math.min(0.7 / peak, 10.0)).toStringAsFixed(3)}',
        );
      }
      final mel = _dynEncoder ? null : _mel.compute(voicedPcm);
      final trimmed = _dynEncoder ? _mel.computeTrimmed(voicedPcm) : null;
      trace('mel');
      final frames = trimmed?.frames ?? WhisperMel.maxFrames;
      final melValue = await OrtValue.fromList(trimmed?.mel ?? mel!, [
        1,
        WhisperMel.nMels,
        frames,
      ]);
      final encOut = await _encoder.run({'mel': melValue});
      await melValue.dispose();
      // 动态图的输出是 [1,L,1024]（多一个 batch 维），fixed 图是 [390,1024]，
      // 名字也不同；下面按扁平长度取 token 数，两种形状都能吃。
      final audioValue = encOut[_dynEncoder ? 'embeds' : 'audio_embeds']!;
      final audioRaw = await audioValue.asFlattenedList();
      await audioValue.dispose();
      final audioFlat = audioRaw is Float32List
          ? audioRaw
          : Float32List.fromList(
              audioRaw.map((e) => (e as num).toDouble()).toList(),
            );
      final audioTokens = audioFlat.length ~/ 1024;
      trace('encoder');

      // 2) 拼 inputs_embeds + prefill + 自回归，一次完整解码。
      //
      // 12-15 A01：一句「…在二楼咖啡区碰面。」被 VAD 切成 2.7s + 0.5s，尾段
      // 本来是「碰面」，却因为上下文接力把上一句 9tok 原样复读，被
      // `_stripContextPrefix` 整段摘空 → 用户听到/看到的就是「碰面」丢了。
      // 短尾段（<1s）不接上下文、也不做复读摘除 —— 那点音频里装不下整句复读。
      //
      // 12-16（用户 bug：同一句说两遍第二遍不识别）：真重复时模型输出与上一句
      // 上下文**逐 token 全等**，与「模型自己复读上下文」在文本上无法区分；直接
      // 摘前缀会把用户第二遍整句摘空（丢 空文本）。所以把解码包成函数：默认带
      // 上下文解一次；只有「整段输出恰好等于上下文」时才不带上下文重解一次，
      // 让音频本身定夺（见下方 12-16 注释）。
      final zhForced = forced && langToken == _zhToken;

      Future<({
        List<int> outIds,
        List<int> stripped,
        double logProb,
        List<AsrTopStep> steps,
      })> decodeWith(
        List<int> ctx, {
        Map<int, int> forcedTokens = const <int, int>{},
        bool stream = true,
      }) async {
        final promptIds = _promptFor(langToken, contextIds: ctx);
        final seq = <Float32List>[];
        for (final id in promptIds) {
          if (id == _audioPad) {
            for (var t = 0; t < audioTokens; t++) {
              seq.add(
                Float32List.sublistView(audioFlat, t * 1024, (t + 1) * 1024),
              );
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

        var present = <String, OrtValue>{};
        try {
          for (var l = 0; l < _nLayers; l++) {
            present['past_key_$l'] = await OrtValue.fromList(Float32List(0), [
              1,
              _nKvHeads,
              0,
              _headDim,
            ]);
            present['past_value_$l'] = await OrtValue.fromList(Float32List(0), [
              1,
              _nKvHeads,
              0,
              _headDim,
            ]);
          }
          final prefill = <String, OrtValue>{
            'inputs_embeds': await OrtValue.fromList(embeds, [1, s, 1024]),
            'position_ids': await OrtValue.fromList(pos, [1, s]),
            'attn_mask': await OrtValue.fromList(mask, [1, 1, s, s]),
            ...present,
          };
          final prefillBias = _biasDecoder
              ? await _biasFor(const <int>[], zhForced)
              : null;
          final prefillRun = <String, OrtValue>{...prefill};
          if (prefillBias != null) prefillRun['bias'] = prefillBias;
          var out = await _decoder.run(prefillRun);
          await _releaseValues(prefill.values); // 输入喂完即可放，present 由 out 接管
          var cur = await _takeStep(out);
          present = _presentOf(out);
          trace('prefill s=$s');

          // 4) 自回归
          final outIds = <int>[];
          final steps = <AsrTopStep>[];
          var logProb = 0.0;
          var curLen = s;
          for (var step = 0; step < maxTokens; step++) {
            // 方案 A：在被判可疑的位置强制换成候选 token，其余步照旧取图里的 token_id。
            final next = forcedTokens[step] ?? cur.token;
            if (next == _imEnd) break;
            outIds.add(next);
            logProb += cur.logProbOf(next);
            steps.add(AsrTopStep(
              token: next,
              topIds: cur.topIds,
              topScores: cur.topScores,
            ));

            if (stream && onPartial != null) {
              // 回调跑在推理循环里，抛异常会把整次识别炸掉（UI 正在 dispose 之类），
              // 所以吞掉——流式只是体验增强，不能反过来影响结果。
              try {
                final partial = _bodyText(
                  _stripContextPrefix(outIds, ctx),
                  forced: forced,
                );
                // 复读词表时不能流式上屏：空串回传让 UI 退回「识别中…」，最终整句
                // 会被 isHotwordEcho 丢弃；否则 6 秒解码期间用户会看到没说过的词表。
                if (isHotwordEcho(partial) || isHotwordEchoPartial(partial)) {
                  onPartial('', outIds.length);
                } else if (partial.isNotEmpty) {
                  onPartial(partial, outIds.length);
                }
              } catch (_) {}
            }

            final e = await _embedding.lookup(next);
            final p = Int64List(1)..[0] = curLen;
            final feeds = <String, OrtValue>{
              'inputs_embeds': await OrtValue.fromList(e, [1, 1, 1024]),
              'position_ids': await OrtValue.fromList(p, [1, 1]),
              'attn_mask': await OrtValue.fromList(Float32List(curLen + 1), [
                1,
                1,
                1,
                curLen + 1,
              ]),
            };
            // 热词加权：bias 的 OrtValue 是缓存复用的，跑完不能跟着 feeds 一起释放。
            final bias = _biasDecoder ? await _biasFor(outIds, zhForced) : null;
            if (bias != null) feeds['bias'] = bias;
            final prev = present;
            out = await _decoder.run({...feeds, ...prev});
            // 上一轮 KV 已被本次推理读走，立刻释放：每步 92MB，攒两轮就爆。
            await _releaseValues(prev.values);
            if (bias != null) feeds.remove('bias');
            await _releaseValues(feeds.values);
            cur = await _takeStep(out);
            present = _presentOf(out);
            curLen++;
          }

          trace('decode ${outIds.length}tok');
          return (
            outIds: outIds,
            stripped: _stripContextPrefix(outIds, ctx),
            logProb: logProb,
            steps: steps,
          );
        } finally {
          await _releaseValues(present.values);
        }
      }

      /// 方案 A：先贪心解；若存在低 margin 可疑位置，对 top2/top3 候选各自强制
      /// 单路重解整段（复用同一套单路 KV，内存不涨），按长度归一化对数概率择优。
      ///
      /// 只对可疑句加一次 prefill+decode 的耗时（实测约 0.5~1.5s），普通句与
      /// 8154 基线完全一致。图没加载到 top-K 版（回退原版/bias 图）时直接返回贪心。
      Future<({
        List<int> outIds,
        List<int> stripped,
        double logProb,
        List<AsrTopStep> steps,
      })> decodeRanked(List<int> ctx) async {
        final base = await decodeWith(ctx);
        if (!planARerankEnabled || !_topkDecoder || base.steps.isEmpty) {
          return base;
        }
        final bodyStart = forced
            ? 0
            : () {
                final at = base.outIds.indexOf(_asrText);
                return at < 0 ? base.outIds.length : at + 1;
              }();
        final pick = pickAsrSuspicious(
          base.steps,
          marginThreshold: planAMarginThreshold,
          maxCandidates: planAMaxCandidates,
          startIndex: bodyStart,
          skipTokens: _planASkipTokens,
        );
        if (pick == null) return base;

        // 触发很少（10 分钟级别个位数），把原句/替代句文本写进 DiagLog 便于离线核对
        // 「方案 A 到底改对了还是改错了」——只记分数没法和标准答案对账。
        String preview(List<int> ids) {
          final t = _bodyText(_stripContextPrefix(ids, ctx), forced: forced);
          return t.length > 36 ? '${t.substring(0, 36)}…' : t;
        }

        var best = base;
        var tried = 0;
        for (final cand in pick.candidates) {
          if (tried >= planAMaxCandidates) break;
          tried++;
          final alt = await decodeWith(
            ctx,
            forcedTokens: <int, int>{pick.index: cand},
            stream: false,
          );
          final better = asrLengthAcceptable(alt.outIds.length, best.outIds.length) &&
              asrIsBetterAlternative(
                altSum: alt.logProb,
                altLen: alt.outIds.length,
                baseSum: best.logProb,
                baseLen: best.outIds.length,
                minGain: planAMinGain,
              );
          if (verbose || better) {
            final bTxt = preview(best.outIds);
            final aTxt = preview(alt.outIds);
            final verdict = better ? '采用' : '保留';
            debugPrint(
              '[ASR] 方案A idx=${pick.index} margin=${pick.margin.toStringAsFixed(2)} '
              'cand=$cand alt=${alt.logProb.toStringAsFixed(2)}/${alt.outIds.length} '
              'base=${best.logProb.toStringAsFixed(2)}/${best.outIds.length} '
              '$verdict base="$bTxt" alt="$aTxt"',
            );
            await diagLog(
              'asr: 方案A idx=${pick.index} '
              'margin=${pick.margin.toStringAsFixed(2)} $verdict '
              'alt=${alt.logProb.toStringAsFixed(2)}/${alt.outIds.length} '
              'base=${best.logProb.toStringAsFixed(2)}/${best.outIds.length} '
              'base="$bTxt" alt="$aTxt"',
              sync: true,
            );
          }
          if (better) best = alt;
        }
        return best;
      }

      final ctx = useContextForSegment(pcm16k.length)
          ? _contextForPrompt(forced)
          : const <int>[];
      if (verbose && ctx.isNotEmpty) {
        debugPrint('[ASR] 上下文接力 ${ctx.length}tok');
      }
      var res = await decodeRanked(ctx);
      if (verbose && res.stripped.length != res.outIds.length) {
        debugPrint('[ASR] 复读 ${res.outIds.length - res.stripped.length}tok 已摘');
      }
      if (_isFullContextRepeat(res.outIds, ctx)) {
        // 输出整段 == 上一句上下文：两种可能——模型凭 prior 复读了上下文，或者
        // 用户真的把同一句话又说了一遍。**不带上下文再解一次，让音频定夺**：
        // 真重复 → 干净的解码同样会得到这句话；只是模型复读 → 拿掉 prior 就没了。
        trace('ctx 全等，无上下文重解');
        final raw = await decodeRanked(const <int>[]);
        if (raw.stripped.isNotEmpty) {
          res = raw;
        } else if (verbose) {
          debugPrint('[ASR] 无上下文重解为空 → 判为模型复读上下文，丢弃');
        }
      }

      // 5) 解析 `language X<asr_text>正文`，只取正文
      final rawText = _bodyText(
        res.stripped,
        fallbackAll: true,
        forced: forced,
      );
      final echo = isHotwordEcho(rawText);
      final text = echo
          ? ''
          : (textCorrectionEnabled && zhForced)
              ? correctAsrText(rawText)
              : rawText;
      if (verbose) {
        debugPrint(
          '[ASR] 语种=${srcLang ?? 'auto'}${forced ? '（强制）' : ''}'
          '${echo ? ' 热词复读已丢弃' : ''}',
        );
      }

      return AsrResult(
        text: text,
        tokens: res.outIds.length,
        elapsed: sw.elapsed,
        // 复读的整句不能进上下文接力：下一段会接着把词表续写下去。
        bodyIds: echo
            ? const <int>[]
            : _bodyIdsOf(res.stripped, forced: forced),
      );
    } finally {
      _busy = false;
    }
  }

  /// 短于 1 秒的尾段不接上下文：A01 实测 0.5s 尾段「碰面」被上一句 9tok
  /// 复读后整段摘空，等于把句尾词吞掉。1s 以上的正常段不受影响。
  static const double shortSegmentNoContextSeconds = 1.0;

  static bool useContextForSegment(int pcm16kSamples) =>
      pcm16kSamples / WhisperMel.sampleRate >= shortSegmentNoContextSeconds;

  /// 本次真正要塞进 prompt 的历史 token（末尾截断到 [maxContextTokens]）。
  ///
  /// 取**末尾**而不是开头：接力要的是「刚说完的那半句」，不是「这一段的第一句」。
  List<int> _contextForPrompt(bool forced) {
    if (!contextPromptEnabled || !forced || _contextIds.isEmpty) {
      return const <int>[];
    }
    if (_contextIds.length <= maxContextTokens) return _contextIds;
    return _contextIds.sublist(_contextIds.length - maxContextTokens);
  }

  /// 模型把上下文的 id 原样复读出来时，把这段前缀摘掉。
  ///
  /// 只在**逐 token 全等**时才摘：错一个就整段保留，因为「开头碰巧同几个字」
  /// 是很正常的（用户在重复自己的话），按文本松匹配摘前缀会真把用户说的字吃掉
  /// —— 这类丢字的账在 12-09 已经付过一次（`stripRepeatedPrefix` 那 6 个字）。
  static List<int> _stripContextPrefix(List<int> outIds, List<int> ctx) {
    if (ctx.isEmpty || outIds.length < ctx.length) return outIds;
    for (var i = 0; i < ctx.length; i++) {
      if (outIds[i] != ctx[i]) return outIds;
    }
    return outIds.sublist(ctx.length);
  }

  /// 从生成结果里取出「正文 token id」，给下一次做 prompt 接力。
  ///
  /// 必须和 [_bodyText] 用**同一套** boundary：那边跳 `language X` / `<asr_text>`
  /// 拿文本，这边也跳，否则存进去的 id 会带控制符号，复读比对永远不命中。
  static List<int> _bodyIdsOf(List<int> ids, {required bool forced}) {
    final start = ids.indexOf(_asrText);
    final List<int> body;
    if (forced) {
      body = start < 0 ? ids : ids.sublist(start + 1);
    } else {
      // 没强制语种时 `<asr_text>` 之前是模型自己吐的 `language Y`，整段都不是正文。
      // 标记根本没出现（退化输出）就当作没有正文 —— 拿控制 token 当上下文有害无益。
      body = start < 0 ? const <int>[] : ids.sublist(start + 1);
    }
    return [
      for (final id in body)
        if (id != _imEnd && id != _language) id,
    ];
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
  String _bodyText(
    List<int> outIds, {
    bool fallbackAll = false,
    bool forced = false,
  }) {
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
    return _bpe
        .decode(outIds.sublist(start + 1), skip: {_imEnd, _language})
        .trim();
  }

  /// 取本步输出：贪心 token +（top-K 图时）top_ids / top_scores。
  ///
  /// 三个输出都必须立刻 dispose：ORT 原生张量 GC 不收，留着就是泄漏。
  Future<_DecStep> _takeStep(Map<String, OrtValue> out) async {
    final tv = out.remove('token_id');
    if (tv == null) {
      throw StateError('decoder 输出缺 token_id');
    }
    final list = await tv.asFlattenedList();
    await tv.dispose();
    final token = (list.first as num).toInt();
    if (!_topkDecoder) {
      return _DecStep(token: token);
    }
    var topIds = const <int>[];
    final idsV = out.remove('top_ids');
    if (idsV != null) {
      final l = await idsV.asFlattenedList();
      await idsV.dispose();
      topIds = [for (final e in l) (e as num).toInt()];
    }
    var topScores = const <double>[];
    final scV = out.remove('top_scores');
    if (scV != null) {
      final l = await scV.asFlattenedList();
      await scV.dispose();
      topScores = [for (final e in l) (e as num).toDouble()];
    }
    return _DecStep(token: token, topIds: topIds, topScores: topScores);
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

/// 单步 decoder 输出：贪心 token 及（top-K 图时）top-K 候选与对数概率。
class _DecStep {
  final int token;
  final List<int> topIds;
  final List<double> topScores;

  const _DecStep({
    required this.token,
    this.topIds = const <int>[],
    this.topScores = const <double>[],
  });

  /// 指定 token 在本步分布下的对数概率。
  ///
  /// 贪心步取 top1；方案 A 重解时候选来自原贪心步的 top-K，也能命中。
  /// 没有 top-K 输出（旧图/回退）时返回 0，仅表示打分不可用。
  double logProbOf(int chosen) {
    if (topScores.isEmpty) return 0;
    final at = topIds.indexOf(chosen);
    if (at >= 0 && at < topScores.length) return topScores[at];
    return topScores.first;
  }
}

class AsrResult {
  final String text;
  final int tokens;
  final Duration elapsed;

  /// 正文部分的 token id（已去掉 `language X`、`<asr_text>`、结束符）。
  ///
  /// 唯一用途：给下一次识别做 prompt 接力（[OnnxAsrEngine.setContext]）。
  /// **也是唯一能拿到「上一段文本的 token 序列」的地方** —— `vocab.json` 只够
  /// 解码、编不了码，想把上一段文本重新编码回 token 是走不通的；而生成它的那串
  /// id 本来就在手里，原样留着就是零成本。
  final List<int> bodyIds;

  const AsrResult({
    required this.text,
    required this.tokens,
    required this.elapsed,
    this.bodyIds = const <int>[],
  });

  bool get isEmpty => text.isEmpty;
}
