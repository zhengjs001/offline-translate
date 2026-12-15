import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/diag.dart';
import '../../core/languages.dart';
import '../../core/infer_gate.dart';
import 'qwen_tokenizer.dart';

/// Qwen3-0.6B 的 ONNX 推理（自托管整包，不依赖 Google）。
///
/// 模型来自资源包 `mt.qwen3-0.6b`，目录内文件：
/// - `model_int4.onnx` + `.data`  图 + 504 MB 权重（MatMulNBits 4-bit，**首选**）
/// - `model_int8.onnx` + `.data`  图 + 718 MB 权重（int8，4-bit 不可用时回退）
/// - `tokenizer.json`            byte-level BPE 词表
/// - `config.json`               28 层 / 8 个 KV 头 / 128 维
///
/// 图是标准 HF 因果语言模型导出：输入 `input_ids` / `attention_mask` /
/// `position_ids` + 28 组 `past_key_values.N.{key,value}`，输出 `logits`
/// `[1,S,151936]` 与 28 组 `present.*`。所以解码器要自己维护 KV 缓存。
///
/// 三处与 ASR 不同、必须留意的坑：
/// 1. **logits 是全词表**，不是图内 ArgMax。prefill 一次回传 S×151936 个浮点
///    （40 token 约 24 MB），所以只取最后一行做 argmax，绝不整段转 List。
/// 2. **KV 是原生张量**，Dart 侧只有句柄，GC 不回收。每步跑完立刻 dispose 上一轮，
///    否则 28 层 × 2 张量一路攒到 OOM。
/// 3. **模型自带 thinking 模式**：不预先填好空的 `<think></think>`，它会先自问
///    自答一大段再翻译（实测 64 token 里 60 个是思考）。这里直接把空思考块
///    拼进 prompt，让它第一个 token 就是译文。
class Qwen3MtEngine {
  static const String modelId = 'mt.qwen3-0.6b';

  /// 资源包内必须齐的文件。
  ///
  /// 这里只要求词表：模型图有两档——`model_int4.onnx`（约 504 MB，4-bit，
  /// 语音页与 ASR 共存时靠它腾出内存）和 `model_int8.onnx`（约 718 MB）。
  /// 哪个在就用哪个，具体由图检测 + 加载回退决定，写死会逼老包判「不完整」。
  static const List<String> requiredFiles = ['tokenizer.json'];

  /// 模型图候选，按优先级排列：4-bit 在前。
  static const List<String> graphFiles = ['model_int4.onnx', 'model_int8.onnx'];

  /// 在 [dir] 里找一份**图 + 外部数据都齐**的模型，返回文件名。
  ///
  /// 只查 `.onnx` 不够：外部数据缺失时会话建不起来，不能算可用。
  static String? findGraph(Directory dir) {
    for (final name in graphFiles) {
      if (File('${dir.path}/$name').existsSync() &&
          File('${dir.path}/$name.data').existsSync()) {
        return name;
      }
    }
    return null;
  }

  /// 仅用于自检页 / 日志的体量参考（int4 约 542 MB），不参与任何判定。
  static const int approxBytes = 767926131;

  static const int _imEnd = 151645;

  static const int _nLayers = 28;
  static const int _nKvHeads = 8;
  static const int _headDim = 128;
  static const int _vocab = 151936;

  /// 拼在 `assistant\n` 之后：空思考块 + 一个**开引号**。
  ///
  /// 前半截（`<think>\n\n</think>\n\n`）是 chat_template 在 `enable_thinking=false`
  /// 时的原样输出，预填之后模型第一个 token 就是译文。字符串形式便于走分词器
  /// （`<think>` 在词表里是单个特殊 token，分词器认得）。
  ///
  /// 后半截那个 `"` 是 12-09 补的，专治 4-bit 之后的**自述泄漏**：空的思考块只能
  /// 挡住「思考」，挡不住「解题旁白」。同一句「好，开始。」int8 出 4 token 的
  /// `Hello, start.`，int4 却出 205 token 的 `Okay, let's start by understanding
  /// the context. The user provided a Chinese sentence…`，界面上就是一整段英文
  /// 独白。把开引号预填进去，模型一开口就处在「引文内部」，没有位置自述——
  /// 实测 23 条（中英双向、含全部两三字短句）泄漏从 6 条降到 **0** 条，代价 1 token。
  static const String _prefill = '<think>\n\n</think>\n\n"';

  // 不是 late final：dispose 之后再 warmUp 要能重新建会话。
  late OnnxRuntime _ort;
  OrtSession? _session;
  QwenTokenizer? _tok;
  bool _loaded = false;
  bool _busy = false;

  /// 打包调试开关：`--dart-define=MT_VERBOSE=true`。
  static const bool verbose = bool.fromEnvironment('MT_VERBOSE');

  bool get isLoaded => _loaded;
  bool get isBusy => _busy;

  /// 模型目录：与 ASR 同一条规则（应用私有 support 目录下的 `models/<包 id>`）。
  Future<Directory?> resolveModelDir() async {
    final support = await getApplicationSupportDirectory();
    final candidates = <Directory>[Directory('${support.path}/models/$modelId')];
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) candidates.add(Directory('${ext.path}/models/$modelId'));
    } catch (_) {
      // iOS / 桌面没有外部目录，正常情况。
    }
    for (final d in candidates) {
      if (_isComplete(d)) return d;
    }
    return null;
  }

  bool _isComplete(Directory dir) {
    for (final f in requiredFiles) {
      if (!File('${dir.path}/$f').existsSync()) return false;
    }
    return findGraph(dir) != null;
  }

  /// 实际建会话用的图（`model_int4.onnx` / `model_int8.onnx`），仅诊断用。
  String? get loadedGraph => _graphName;
  String? _graphName;

  /// 建会话 + 读词表。int4 约 1.1 s / int8 约 2.9 s（热缓存）。
  ///
  /// **4-bit 优先，失败退回 int8**：iOS 的 onnxruntime 静态库里确实有
  /// `MatMulNBits` 算子，但安卓 ABI / 个别旧机型未必齐全。建会话抛异常时
  /// 静默降一档，比让用户看到「资源包损坏」要好得多。
  Future<void> ensureLoaded(String dir) async {
    if (_loaded) return;
    final sw = Stopwatch()..start();
    _ort = OnnxRuntime();
    Object? lastErr;
    for (final name in graphFiles) {
      if (!File('$dir/$name').existsSync()) continue;
      try {
        _session = await _ort.createSession('$dir/$name');
        _graphName = name;
        lastErr = null;
        break;
      } catch (e) {
        lastErr = e;
        _session = null;
        // 继续试下一档；int4 不被支持时这就是唯一的一行线索。
        debugPrint('[MT] $name 建会话失败，尝试下一档: ${e.runtimeType}: $e');
      }
    }
    if (_session == null) {
      throw StateError('MT 没有可用的模型图: $lastErr');
    }
    final tSession = sw.elapsedMilliseconds;
    sw.reset();
    _tok = await QwenTokenizer.load('$dir/tokenizer.json');
    final tTok = sw.elapsedMilliseconds;
    _loaded = true;
    if (verbose) {
      debugPrint('[MT] 加载完成 graph=$_graphName session=${tSession}ms '
          'tokenizer=${tTok}ms');
    }
  }

  Future<void> dispose() async {
    await _session?.close();
    _session = null;
    _loaded = false;
  }

  /// 翻译一段文本。返回纯译文（已去掉 thinking 残渣与首尾引号）。
  Future<String> translate(
    String text, {
    required String srcLang,
    required String tgtLang,
    int? maxNewTokens,
  }) async {
    if (!_loaded || _session == null) throw StateError('MT engine not loaded');
    if (_busy) throw StateError('MT engine busy');
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    // 整段生成一口气占住闸，不逐 token 交棒：一次翻译全程 1~3 s，比 TTS 一个
    // piece 还短；按 token 让出只会把译文到屏时间推后好几秒。
    return InferGate.instance.run(
      InferGate.mt,
      'mt',
      () => _translateInner(trimmed, srcLang, tgtLang, maxNewTokens),
    );
  }

  Future<String> _translateInner(
    String trimmed,
    String srcLang,
    String tgtLang,
    int? maxNewTokens,
  ) async {
    // 闸内再确认一次：排队期间可能有别的翻译先跑完并改了 `_busy`（正常不会，
    // 因为都串在同一个闸里；留这条只为万一有绕过闸的调用方时立刻炸出来）。
    if (_busy) throw StateError('MT engine busy');
    _busy = true;
    final sw = Stopwatch()..start();
    try {
      final limit = maxNewTokens ?? _budget(trimmed);
      final first = await _generate(_prompt(trimmed, srcLang, tgtLang), limit);
      final raw = cleanOutput(first);
      if (!looksLikeLeak(raw, trimmed)) {
        if (verbose) {
          debugPrint('[MT] $srcLang→$tgtLang ${first.length}tok '
              '${sw.elapsedMilliseconds}ms');
        }
        return raw;
      }
      // 罕见分支：模型没按格式出译文，而是开始自述（「The user provided a
      // Chinese sentence…」）。换一个起手式重来一次——把原文也括进引号，实测能
      // 把剩下那一两条压回去。只有走到这里才多付约 1 s，正常路径零成本。
      unawaited(diagLog('mt: 首次输出疑似自述，换括引号重试 ${first.length}tok "$trimmed"'));
      final second = await _generate(
        _prompt(trimmed, srcLang, tgtLang, quoted: true),
        limit,
      );
      final alt = cleanOutput(second);
      if (verbose) {
        debugPrint('[MT] 重试 ${second.length}tok ${sw.elapsedMilliseconds}ms');
      }
      if (!looksLikeLeak(alt, trimmed)) return alt;
      // 两次都跑偏：取短的那份。长的那份一定是旁白，短的至少可能译了个开头。
      return alt.length <= raw.length ? alt : raw;
    } finally {
      _busy = false;
    }
  }

  /// prefill 每块 token 上限。
  ///
  /// 单次回传 logits 的体量 = 块长 × 151936 × 4 B：32 token 只有 19.4 MB。
  /// 整段一次 prefill 时源文本超过约 110 token（≈ 88 个汉字）logits 就超过
  /// 64 MB，Android 侧 `StandardMessageCodec` 的 `ByteArrayOutputStream` 要
  /// 翻倍申请 128 MB（Java 堆上限 256 MB）→ OOM 闪退（12-15 实测，Legend）。
  /// 所以 prefill 必须切块，且只有最后 1 个 token 单独一步回传 logits。
  @visibleForTesting
  static const int prefillChunkTokens = 32;

  /// 预填充块区间：覆盖 `[0, n-1)`，最后 1 个 token 留给单独一步取 logits。
  @visibleForTesting
  static List<(int, int)> prefillRanges(int n, {int chunk = prefillChunkTokens}) {
    final out = <(int, int)>[];
    if (n <= 1 || chunk <= 0) return out;
    for (var i = 0; i < n - 1; i += chunk) {
      out.add((i, math.min(i + chunk, n - 1)));
    }
    return out;
  }

  /// 跑一次完整生成，返回**原始**解码文本（未清洗，含结尾引号）。
  Future<String> _generate(String prompt, int limit) async {
    final Map<String, OrtValue> past = {};
    try {
      final ids = (_tok!).encode(prompt);
      if (ids.isEmpty) return '';
      // **prefill 必须分块，中间块的 logits 不取回**（见 [prefillChunkTokens]）：
      // 中间块只要把 KV 往前推，logits 算出来直接 dispose；最后 1 个 token
      // 单独跑一次，回传的 logits 只有 [1,1,151936]（0.6 MB）。
      var curLen = 0;
      for (final (a, b) in prefillRanges(ids.length)) {
        final prev = Map<String, OrtValue>.of(past);
        final step = await _run(ids.sublist(a, b), prev, pastLen: curLen);
        await _release(prev.values);
        await step.logits.dispose();
        past
          ..clear()
          ..addAll(step.present);
        curLen = b;
      }
      final prev = Map<String, OrtValue>.of(past);
      var out = await _run([ids.last], prev, pastLen: curLen);
      await _release(prev.values);
      var next = await _argmaxLast(out.logits, 1);
      await out.logits.dispose();
      past
        ..clear()
        ..addAll(out.present);
      curLen++;

      final produced = <int>[];
      for (var step = 0; step < limit; step++) {
        if (next == _imEnd) break;
        produced.add(next);
        final prev = Map<String, OrtValue>.of(past);
        out = await _run([next], past, pastLen: curLen);
        await _release(prev.values);
        next = await _argmaxLast(out.logits, 1);
        await out.logits.dispose();
        past
          ..clear()
          ..addAll(out.present);
        curLen++;
      }
      return _tok!.decode(produced, skip: {_imEnd});
    } finally {
      await _release(past.values);
    }
  }

  /// 输出预算：中文一句话约等于字数×1.2 个 token，英文略多，留 2 倍余量。
  static int _budget(String text) {
    final guess = (text.runes.length * 2.2).ceil() + 24;
    return guess.clamp(48, 256);
  }

  /// [quoted] 为 true 时把原文用双引号括起来。
  ///
  /// 只给「首次生成被判定为自述」的重试用：换一个起手式往往就能跳出旁白模式
  /// （实测 `How much is this?` 这类短问句偶发，括起来后恢复正常）。
  String _prompt(String text, String src, String tgt, {bool quoted = false}) {
    final srcName = Languages.byCode(src)?.en ?? src;
    final tgtName = Languages.byCode(tgt)?.en ?? tgt;
    final body = quoted ? '"$text"' : text;
    // 与 Python 侧逐句对比过的最优形式：**不带 system**，一句直接指令。
    // 带 system 的版本在「请把会议纪要发我一份」这类短句上会丢信息，且 prefill
    // 多 30 个 token（每多一个 token 都要多跑一次前向）。
    return '<|im_start|>user\n'
        'Translate the following $srcName text into $tgtName:\n$body'
        '<|im_end|>\n'
        '<|im_start|>assistant\n$_prefill';
  }

  /// 清掉模型可能吐出的思考块、特殊标记与包裹引号。
  ///
  /// 注意结尾那个引号：`_prefill` 预填了开引号，模型自己会补一个闭合引号，
  /// 所以正常输出的形状是 `译文"`。只在**引号个数为奇数**时删掉最后一个 ——
  /// 译文本身带成对引号（原句在引述别人的话）时不能动。
  @visibleForTesting
  static String cleanOutput(String raw) {
    var s = raw;
    // 未闭合的 think 直接截断：0.6B 偶尔会把思考写一半就转正文。
    final open = s.indexOf('<think>');
    if (open >= 0) {
      final close = s.indexOf('</think>', open);
      s = close >= 0 ? s.substring(0, open) + s.substring(close + 8) : s.substring(0, open);
    }
    s = s.replaceAll(RegExp(r'<\|[a-z_]+\|>'), '');
    s = s.trim();
    // 预填开引号留下的落单闭合引号。
    if ('"'.allMatches(s).length.isOdd && s.endsWith('"')) {
      s = s.substring(0, s.length - 1).trim();
    }
    // 模型自己又加了一层引号：`_prefill` 已经把开引号喂进去了，正常输出的形状是
    // `译文"`，绝不该以 `"` 开头。12-09 19:35:03 实测输出
    // `"Let's start testing." I speak Chinese, you speak English.` —— 它把第一句
    // 括起来当成引用，于是引号成对出现（偶数），下面「整体成对」那条规则兜不住。
    // 这里只认「引号打头」这一种形状：剥掉到下一个引号为止的一段，剩下的接回去。
    // 宁可留一个孤立的闭合引号，也不能把译者自己写的引号当噪声删。
    if (s.startsWith('"')) {
      final close = s.indexOf('"', 1);
      if (close < 0) {
        // 只有开头这一个引号，没闭合 —— 就是模型自己多写的，直接去掉。
        s = s.substring(1).trim();
      } else {
        final rest = s.substring(close + 1).trim();
        // rest 空 = 整句被一对引号包住，留给下面「整体成对」那条去剥。
        if (rest.isNotEmpty) s = '${s.substring(1, close).trim()} $rest';
      }
    }
    // 整体被引号 / 书名号包住时去掉一层 —— 模型常把译文当引用返回。
    for (final pair in [
      ('"', '"'),
      ('“', '”'),
      ('「', '」'),
      ('《', '》'),
    ]) {
      if (s.length > 1 && s.startsWith(pair.$1) && s.endsWith(pair.$2)) {
        s = s.substring(1, s.length - 1).trim();
      }
    }
    return s;
  }

  /// 输出是「模型自述」而不是译文？
  ///
  /// 4-bit 之后的 0.6B 偶发这种情况：不出译文，先写一段
  /// `Okay, let's start by understanding the context. The user provided a Chinese
  /// sentence: "好，开始。" which translates to…`。长度检查抓大头（旁白一定比译文长
  /// 好几倍），旁白特征词抓漏网的短版本。
  ///
  /// 判据刻意保守：只有**同时**满足「比原文长很多」或「命中旁白特征词」才认，
  /// 宁可漏判交给重试也不要误判 —— 误判会把正常译文丢掉换成重试结果。
  @visibleForTesting
  static bool looksLikeLeak(String out, String src) {
    if (out.isEmpty) return false;
    const markers = [
      'The user',
      'the sentence',
      'I need to',
      'translates to',
      "Here's the translation",
      'Let me translate',
      '这句话的意思',
      '翻译为',
      '用户提供的',
    ];
    if (markers.any(out.contains)) return true;
    // 中→英字符数大约 3 倍，英→中大约 0.6 倍；留到 8 倍只会命中旁白。
    final limit = math.max(60, src.runes.length * 8);
    return out.runes.length > limit;
  }

  Future<_Step> _run(List<int> ids, Map<String, OrtValue> past, {int pastLen = 0}) async {
    final n = ids.length;
    final feeds = <String, OrtValue>{
      'input_ids': await OrtValue.fromList(Int64List.fromList(ids), [1, n]),
      'attention_mask': await OrtValue.fromList(Int64List.fromList(List<int>.filled(pastLen + n, 1)), [1, pastLen + n]),
      'position_ids': await OrtValue.fromList(
        Int64List.fromList([for (var i = 0; i < n; i++) pastLen + i]),
        [1, n],
      ),
    };
    if (past.isEmpty) {
      // 首轮：28 层各喂一个长度为 0 的 KV，让图的形状推导有依据。
      for (var l = 0; l < _nLayers; l++) {
        feeds['past_key_values.$l.key'] = await OrtValue.fromList(Float32List(0), [1, _nKvHeads, 0, _headDim]);
        feeds['past_key_values.$l.value'] = await OrtValue.fromList(Float32List(0), [1, _nKvHeads, 0, _headDim]);
      }
    } else {
      for (var l = 0; l < _nLayers; l++) {
        feeds['past_key_values.$l.key'] = past['present.$l.key']!;
        feeds['past_key_values.$l.value'] = past['present.$l.value']!;
      }
    }
    final out = await _session!.run(feeds);
    // 输入侧的张量喂完即可释放；past 那批是上一轮的产物，由调用方按轮次回收。
    for (final entry in feeds.entries) {
      if (entry.key.startsWith('past_key_values')) continue;
      try {
        await entry.value.dispose();
      } catch (_) {}
    }
    final logits = out.remove('logits')!;
    return _Step(logits, out);
  }

  /// 只取最后一个位置的 argmax。
  ///
  /// `logits` 形状是 `[1, S, 151936]`，前 S-1 行都是中间前缀的概率分布，
  /// 只有最后一行是「下一个 token」。平台通道没有切片能力，所以整段取回来
  /// 再按偏移量扫描最后一行（prefill 40 token 约 24 MB，一次性开销）。
  static Future<int> _argmaxLast(OrtValue logits, int seq) async {
    final flat = await logits.asFlattenedList();
    final base = (seq - 1) * _vocab;
    var best = 0;
    var bestV = double.negativeInfinity;
    for (var i = 0; i < _vocab; i++) {
      final v = (flat[base + i] as num).toDouble();
      if (v > bestV) {
        bestV = v;
        best = i;
      }
    }
    return best;
  }

  static Future<void> _release(Iterable<OrtValue> values) async {
    for (final v in values) {
      try {
        await v.dispose();
      } catch (_) {}
    }
  }
}

class _Step {
  final OrtValue logits;
  final Map<String, OrtValue> present;
  _Step(this.logits, this.present);
}
