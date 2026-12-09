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
    this.minVoicedRatio = 0.02,
    this.voicedRelPeak = 0.08,
    this.peakFloor = 0.012,
    this.peakOverNoise = 5.0,
  });

  /// 听译/面对面都是 16k 单声道。
  final int sampleRate;
  final int frameMs;

  /// A 的「短段」门槛。超过这个长度，即使文本是「嗯」也留着 ——
  /// 那多半是「嗯，我觉得……」被切在了语气词后面，宁留勿丢。
  final int shortSegmentMs;

  /// A 的「极短文本」门槛（去掉标点后的字符数）。
  final int shortTextMaxChars;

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

  /// 整句匹配的长幻觉串，**不受 [shortTextMaxChars] 限制**（否则
  /// "thanksforwatching" 有 17 个字符，永远进不来）。
  ///
  /// 这几条是 Whisper 系模型在静音段的经典输出，Qwen3-ASR 同样会吐；
  /// 但只有「整句就是它」才算幻觉 —— 一句话中间出现 "thanks" 是正常内容。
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
    if (ms < shortSegmentMs) {
      if (norm.length <= shortTextMaxChars && fillerWords.contains(norm)) {
        return 'text:filler "$norm" (${ms}ms)';
      }
      if (fillerPhrases.contains(norm)) {
        return 'text:phrase "$norm" (${ms}ms)';
      }
    }

    final audio = _audioReject(pcm);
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
