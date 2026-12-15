import 'dart:math' as math;
import 'dart:typed_data';

/// 识别结果的「非语音」闸门（方案 A + B）。
///
/// 为什么需要它：VAD 只判能量（见 `vad.dart`），清嗓、拖长的鼻音、耳机提示音、
/// 环境人声只要持续 400ms 就会被切成一句；而 ASR 是**生成式**模型，prompt 里
/// 预填了 `language X<asr_text>`，没有「无语音」出口 —— 音频里没字它也必须吐字，
/// 概率最高的就是「嗯」「系统」这类高频词。结果就是屏幕上凭空多出几条
/// 「嗯。/ Well.」，还会继续翻译、自动播报，把真正的对话流打断。
///
/// 两层判据，各管一类：
/// - **A 文本层**：短段 + 极短文本 + 命中填充词表。治「嗯」「系统」这种模型先验。
/// - **B 音频层**：段内峰值、动态范围、有效语音占比。治提示音、稳态噪声这类
///   根本没人在说话的段。
///
/// B 放在结果层重算，而不是塞进 VAD：VAD 是每 20ms 一次的热路径，多算一遍
/// 帧能量没必要；这里一段只算一次（50 帧 RMS），代价可忽略，而且**只看已经
/// 决定送识别的段**，不会影响切句行为。
class AsrGate {
  const AsrGate({
    this.sampleRate = 16000,
    this.frameMs = 20,
    this.shortSegmentMs = 1200,
    this.shortTextMaxChars = 4,
    this.minCharsPerSecond = 1.0,
    this.minVoicedRatio = 0.02,
    this.voicedRelPeak = 0.08,
    this.peakFloor = 0.012,
    this.peakOverNoise = 2.5,
  });

  /// 听译/面对面都是 16k 单声道。
  final int sampleRate;
  final int frameMs;

  /// A 的「短段」门槛。超过这个长度，即使文本是「嗯」也留着 ——
  /// 那多半是「嗯，我觉得……」被切在了语气词后面，宁留勿丢。
  final int shortSegmentMs;

  /// A 的「极短文本」门槛（去掉标点后的字符数）。
  final int shortTextMaxChars;

  /// A 的语速下限（字/秒）。**为「长噪声段」这条漏洞而加**（12-14）。
  ///
  /// 真机现场：`2.8s → "嗯。"`、`6.0s → "嗯。"` 都被翻译并播报了。原因是
  /// 原判据要求 `ms < shortSegmentMs` 才查词表 —— 噪声攒够 1.2 s 以上就整类放行。
  ///
  /// 改成「字/秒」：整段只吐 1~2 个字、却占了一秒以上，那不是人在说话。而
  /// 「嗯，我觉得可以」有 6 个字、语速正常，**不会被误杀**（这也是原判据
  /// 「宁留勿丢」的初衷）。取 1.0：正常中文约 3~5 字/秒，英语约 2~3 词/秒。
  final double minCharsPerSecond;

  /// B：有效语音帧占比下限。**几乎等于不拦，只兜底「单帧爆音」。**
  ///
  /// 这个字段的来历值得记一笔，免得以后又被当成可靠判据：
  /// - 原来 0.35：真机 10:48 连续五句正常说话被全丢（voiced 12%~26%）。
  /// - 降到 0.10：10:57 仍误丢一句 `voiced=9%`，而旧包那几段是 6%/8%/9%/13%。
  /// - 最终 0.02：只拦「整段只有一两帧有能量」（碰麦、单次爆音）。
  ///
  /// 为什么这条判据不可靠：它是「帧 RMS ≥ **段内峰值**的 8%」。一段 4~5 秒的话
  /// 里只要有换气、弱读音节、句间停顿，或者段首有个稍响的爆破音把峰值抬高，
  /// 其余帧就全落到阈值下 —— 正常说话的占比能低到 6%。
  ///
  /// 而提示音段大约 20%，**和真实语音完全重叠**，靠占比根本分不开。提示音改由
  /// 文本层拦它的典型幻觉输出（`text:filler` / `text:phrase` / `text:empty`）；
  /// 稳态噪声交给 [peakOverNoise]，太轻的段交给 [peakFloor]。
  ///
  /// 原则：宁可偶尔多一条「嗯」，不能吞掉用户真正说的话。
  final double minVoicedRatio;

  /// B：判定「这一帧有声音」的相对阈值（相对段内峰值）。
  ///
  /// 取 0.08（约 −22 dB）而不是更高：真实语音的爆破音与轻辅音起伏很大，
  /// 阈值抬到 0.15 会把弱音节算成静音，长句的占比被压低到误杀。
  final double voicedRelPeak;

  /// B：整段峰值的绝对下限（RMS，约 −38 dBFS）。比这更轻的段不值得送识别。
  final double peakFloor;

  /// B：峰值 / 段内噪声底的倍数。稳态噪声（空调、风扇）这个值接近 1。
  ///
  /// **12-14 由 5.0 降到 2.5。** 真机日志（K80 6119，25 段被弃）实测：
  /// 被 `audio:flat` 丢掉的段，比值 100% 落在 5.0 以下、且绝大多数挤在
  /// **4.2 ~ 4.9**，其中包含 4.8 s、4.5 s 两段连续说话 —— 白丢整句。
  ///
  /// 为什么 5.0 会专挑真话丢：噪声底取的是**段内**帧 RMS 的 15% 分位，而
  /// 连续语音段里这个分位仍是语音（≈ 峰值的 1/4），比值被压到 4~5。稳态
  /// 噪声的比值只有 1~1.5（实测最小 1.9，那是一段 1.0 s 的真空段）。所以
  /// 门槛应当取在 1.5 与 4 之间 —— 2.5。
  ///
  /// **不要再往下降**：1.9 附近已经出现真空段，降到 1.5 等于把纯噪声放进来。
  final double peakOverNoise;

  static const AsrGate instance = AsrGate();

  /// 纯语气词 / 提示音常见词。**故意不收「好」「对」「是」「谢谢」** ——
  /// 那几个是真实应答，吞掉会让用户觉得「我说了没反应」。
  static const Set<String> fillerWords = {
    '嗯', '啊', '哦', '呃', '唉', '哎', '喔', '诶', '欸', '唔', '额', '噢',
    '嗯嗯', '啊啊', '哦哦',
    '系统', '提示音', '请稍候', '字幕',
    'hmm', 'uh', 'um',
  };

  /// 整句匹配的长幻觉串。**两条限制都不适用**：
  ///
  /// - 不受 [shortTextMaxChars] 限制（否则 "thanksforwatching" 有 17 个字符，
  ///   永远进不来）；
  /// - 不受 [shortSegmentMs] 限制（12-14 去掉）。原来只有 `ms < 1200` 才查这张
  ///   表，于是噪声段攒过 1.2 s 就整类放行 —— 长噪声段吐这句的概率反而更高
  ///   （段越长，模型越有空间「编」）。
  ///
  /// 这几条是 Whisper 系模型在静音段的经典输出，Qwen3-ASR 同样会吐；
  /// 但只有「整句就是它」才算幻觉 —— 一句话中间出现 "thanks" 是正常内容。
  ///
  /// 代价明写在这里：万一用户真的对着手机说了整句 "Thanks for watching"，
  /// 这句会被丢掉。用「整句全等」而不是「包含」已经把这个面压到最小 ——
  /// 录音场景里这句出现的概率远低于噪声段幻觉。
  static const Set<String> fillerPhrases = {
    'thanksforwatching',
    'thankyouforwatching',
    'subtitlesby',
    'pleasesubscribe',
    'subscribetomychannel',
  };

  /// 返回 null = 保留；否则是丢弃原因（只用于打日志，不影响判定）。
  ///
  /// [pcm] 是送进 ASR 的原始段，[text] 是它吐出来的文本。
  String? reject(Float32List pcm, String text) {
    final norm = _normalize(text);
    // 纯标点（「。」「...」）没有任何信息量，ASR 偶尔会只吐一个句号。
    if (norm.isEmpty) return 'text:empty';

    final ms = pcm.length * 1000 ~/ sampleRate;
    // 纯语气词 / 提示音幻觉词：**两条路都要拦**（12-14 补第二条）。
    //   * 短段：原判据，600 ms 的「嗯」；`ms < shortSegmentMs` 那条路。
    //   * 长段：只吐一两个字却占了一秒以上 —— 不是人说话的语速。原来这段
    //     完全在 `if (ms < shortSegmentMs)` 之外，噪声攒够 1.2 s 就整类放行，
    //     真机日志里 `2.8s → "嗯。"`、`6.0s → "嗯。"` 都被翻译播报了。
    if (norm.length <= shortTextMaxChars && fillerWords.contains(norm)) {
      final perSecond = ms <= 0 ? double.infinity : norm.length * 1000 / ms;
      if (ms < shortSegmentMs || perSecond < minCharsPerSecond) {
        return 'text:filler "$norm" (${ms}ms '
            '${perSecond.isFinite ? '${perSecond.toStringAsFixed(1)}字/秒' : ''})';
      }
    }
    // 整句幻觉串：**不设段长前置**（12-14）。
    // 原判据是 `ms < shortSegmentMs &&`，等于「噪声攒够 1.2 s 就放行」——
    // 而段越长、模型越有空间编，长噪声段命中这几条的概率比短段更高。
    if (fillerPhrases.contains(norm)) {
      return 'text:phrase "$norm" (${ms}ms)';
    }

    final audio = _audioReject(pcm);
    // 12-15 F02：6s 纯白噪声吐出「开。会。」并上屏。语速门槛原来只罩
    // fillerWords，「开会」这类普通两字词照样放行。长段 + 只有 1~2 字 +
    // 音频本身平坦（风扇/白噪）→ 必然是幻觉，不是真人说话。
    if (norm.length <= 2 && ms >= 4000) {
      return 'text:slow-flat "$norm" (${ms}ms '
          '${audio ?? 'audio:ok'})';
    }
    if (audio != null) return audio;
    return null;
  }

  /// 只跑音频层，不需要文本。
  ///
  /// 音频层只看 [pcm]，所以**解码前**就能判。放在解码前是纯赚：判死的段本来
  /// 要白跑一次 2~3 s 的 encoder + decoder（还要占住 [InferGate]），而且那样
  /// 流式中间态已经把字打到屏幕上了，识别一结束又被丢掉 —— 用户看到的就是
  /// 「第一句话识别出来，然后又消失」。
  String? rejectAudio(Float32List pcm) => _audioReject(pcm);

  /// 音频层判据。段太短（不足 3 帧）就不判 —— 样本太少，任何比值都不可靠。
  String? _audioReject(Float32List pcm) {
    final frame = sampleRate * frameMs ~/ 1000;
    final n = pcm.length ~/ frame;
    if (n < 3) return null;

    final rms = Float64List(n);
    for (var i = 0; i < n; i++) {
      var sum = 0.0;
      final base = i * frame;
      for (var j = 0; j < frame; j++) {
        final v = pcm[base + j];
        sum += v * v;
      }
      rms[i] = math.sqrt(sum / frame);
    }

    var peak = 0.0;
    for (final v in rms) {
      if (v > peak) peak = v;
    }
    if (peak < peakFloor) {
      return 'audio:tooQuiet peak=${peak.toStringAsFixed(4)}';
    }

    // 噪声底取 15% 分位：段尾已裁到只剩 150ms 静音，用均值会被语音段带高。
    final sorted = Float64List.fromList(rms)..sort();
    final noise = sorted[math.max(0, (n * 0.15).floor())];
    if (peak / math.max(noise, 1e-6) < peakOverNoise) {
      return 'audio:flat peak/noise=${(peak / math.max(noise, 1e-6)).toStringAsFixed(1)}';
    }

    final threshold = math.max(peak * voicedRelPeak, peakFloor);
    var voiced = 0;
    for (final v in rms) {
      if (v >= threshold) voiced++;
    }
    final ratio = voiced / n;
    if (ratio < minVoicedRatio) {
      return 'audio:transient voiced=${(ratio * 100).toStringAsFixed(0)}%';
    }
    return null;
  }

  /// 去标点与空白，小写，只留字母与数字（含中文）。
  ///
  /// 用码点判断而不是正则字符类：中英文标点混排时 `\p{P}` 在 Dart 的正则里
  /// 支持不一致，逐字符判 Unicode 类别最稳。
  static String _normalize(String text) {
    final buf = StringBuffer();
    for (final r in text.runes) {
      if (_isWordRune(r)) buf.writeCharCode(r);
    }
    return buf.toString().toLowerCase();
  }

  static bool _isWordRune(int r) {
    // 0-9 A-Z a-z
    if (r >= 0x30 && r <= 0x39) return true;
    if (r >= 0x41 && r <= 0x5A) return true;
    if (r >= 0x61 && r <= 0x7A) return true;
    // 拉丁扩展（带重音）
    if (r >= 0xC0 && r <= 0x24F) return true;
    // 中日韩、假名、谚文
    if (r >= 0x3040 && r <= 0x30FF) return true;
    if (r >= 0x3400 && r <= 0x4DBF) return true;
    if (r >= 0x4E00 && r <= 0x9FFF) return true;
    if (r >= 0xAC00 && r <= 0xD7AF) return true;
    // 阿拉伯、天城文、泰文等（只要不是标点就留）
    if (r >= 0x0590 && r <= 0x0E7F) return true;
    return false;
  }
}

/// 短时间内「同一句又上一次屏」的兜底去重（12-15 B3 复读专项）。
///
/// 为什么需要第二道网：`OnnxAsrEngine._stripContextPrefix` 只在上下文 token
/// **逐 token 全等**时才摘复读。真机连播两遍实测两种失手：
/// 1. 第一遍被 4.5s 软切拆成两段，`setContext` 最后一次写入是尾段
///    （「会议室开会。」），第二遍的整句不是它的前缀 → 整段保留再上屏；
/// 2. 两遍标点不同（「：」vs「。」）或切点漂移（「楼会议室开会」vs
///    「会议室开会」），token 序列不等 → 同样不命中。
///
/// 这里按**去标点后的文本**比对最近 [windowSeconds] 内已上屏的几条：
/// - 完全相等 → 复读；
/// - 一方包含另一方，且较短方 ≥ [containmentMinChars] 字 → 复读切段/切点
///   漂移出来的半句。实测 8123：第一遍整句 24 字一次上屏，第二遍先出 14 字
///   前缀、再补 5 字尾巴，两段都是原句子串；
/// - **例外（12-15 11:15 真机 bug）**：「京东半年。」→「京东半年，它。」是
///   真人续说，不是复读 —— 前句只有 4 字、后句只多 1 字且以前句开头。凡
///   「长句是短句的严格前缀且只多 ≤[continuationMaxExtra] 字」一律保留；
/// - 短文本（< [minDupChars] 字）不比也不记：用户连说两声「对。」「好。」是
///   正常应答，不能被吞掉。
///
/// 只拦「这一条不上屏」，不改上下文、不影响翻译与播报。窗口过 [windowSeconds]
/// 自动过期，不同会话之间由调用方 [reset] 清空。
class AsrEchoGuard {
  AsrEchoGuard({
    this.windowSeconds = 15,
    this.minDupChars = 4,
    this.containmentMinChars = 5,
    this.continuationMaxExtra = 2,
    this.maxRecent = 8,
  });

  /// 只看最近这么多秒内上屏的气泡。
  final int windowSeconds;

  /// 短于这个字数的文本不参与去重（「对。」「好。」这类真实短应答）。
  final int minDupChars;

  /// 子串判复读时，较短一方至少要有这么多字（「京东半年」4 字不够）。
  final int containmentMinChars;

  /// 长句以短句开头且只多这几个字 → 判为真人续说，不是复读。
  final int continuationMaxExtra;

  /// 最多记多少条最近上屏的文本（比去重窗口更老的会被挤掉）。
  final int maxRecent;

  final List<({String norm, DateTime at})> _recent = [];

  /// 返回 true = 判定为复读/重读，调用方丢弃这一条。
  ///
  /// 判定时把当前文本也记入最近列表（即便返回 true）：连续复读多遍时，
  /// 时间窗口跟着刷新，不会「拦一遍、漏一遍」。
  bool isEcho(String text, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final norm = _norm(text);
    if (norm.length < minDupChars) return false;
    _recent.removeWhere((e) => t.difference(e.at).inSeconds > windowSeconds);
    var hit = false;
    for (final e in _recent) {
      if (e.norm == norm) {
        hit = true;
        break;
      }
      final shorter = e.norm.length <= norm.length ? e.norm : norm;
      final longer = e.norm.length <= norm.length ? norm : e.norm;
      if (shorter.length < containmentMinChars) continue;
      if (!longer.contains(shorter)) continue;
      // 真人把刚说的短句接着说下去：长句以短句开头且只多 1~2 个字。
      // 11:15:42「京东半年。」→ 11:15:47「京东半年，它。」被旧规则误吞。
      if (longer.startsWith(shorter) &&
          longer.length - shorter.length <= continuationMaxExtra) {
        continue;
      }
      hit = true;
      break;
    }
    _recent.add((norm: norm, at: t));
    if (_recent.length > maxRecent) {
      _recent.removeRange(0, _recent.length - maxRecent);
    }
    return hit;
  }

  void reset() => _recent.clear();

  int get recentCount => _recent.length;

  static String _norm(String text) {
    final buf = StringBuffer();
    for (final r in text.runes) {
      if (AsrGate._isWordRune(r)) buf.writeCharCode(r);
    }
    return buf.toString().toLowerCase();
  }
}
