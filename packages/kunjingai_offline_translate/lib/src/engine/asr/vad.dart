import 'dart:math' as math;
import 'dart:typed_data';

/// 极简能量 VAD：把连续的 16k 单声道 PCM 切成「一句一句」。
///
/// 为什么不用模型 VAD：听译是**一直在录**的场景，VAD 要跟 50 帧/秒的音频同频跑。
/// 用 WebRTC/Silero 之类的模型会再占一份 CPU 和几十 MB 内存，而这里真正贵的
/// 是后面的 ASR 推理 —— 切句只要「够准、够便宜」就够了。
///
/// 判定逻辑（三态混合，抗噪 + 抗抖）：
/// 1. **自适应噪声底**：只在非语音帧上更新 `noise = 0.95*noise + 0.05*rms`，
///    阈值取 `max(下限, noise * 倍数)`。空调声、风扇声这类稳态噪声会被自动抬高，
///    不会一直被当成说话。
/// 2. **进入用连续帧确认**（默认 3 帧 = 60ms）：单帧爆音（关门、咳嗽）不开口。
/// 3. **退出用 hangover**（默认 600ms）：句中的自然停顿（换气、"嗯"）不会把一句
///    劈成两半，真正的句尾停顿才会收句。
///
/// 另外两条兜底：短于 [minSpeechMs] 的碎片当噪声丢掉；超过 [maxSegmentMs] 的
/// 长句强制切断 —— 不切的话 ASR 的 mel 会顶到 30 秒上限，后面的内容直接丢。
class VadSegmenter {
  VadSegmenter({
    this.sampleRate = 16000,
    this.frameMs = 20,
    this.minSpeechMs = 400,
    this.hangoverMs = 600,
    this.prerollMs = 200,
    this.tailPadMs = 150,
    this.maxSegmentMs = 12000,
    this.softCutMs = 0,
    this.overlapMs = 200,
    this.softCutRatio = 0.6,
    this.thresholdFloor = 0.008,
    this.noiseFactor = 3.0,
    this.onsetFrames = 3,
  });

  final int sampleRate;
  final int frameMs;

  /// 短于这个时长的「语音」当噪声丢弃（咳嗽、碰麦、单个语气词）。
  final int minSpeechMs;

  /// 静音持续多久算一句结束。
  final int hangoverMs;

  /// 句首回补多少毫秒：VAD 确认「开始说话」时已经过去 60ms，再往前多留一点，
  /// 避免第一个字的声母被切掉。
  final int prerollMs;

  /// 句尾额外保留的静音，让 ASR 有个自然的结束边界。
  final int tailPadMs;

  /// 单句上限，超过强制切断。
  final int maxSegmentMs;

  /// 软切起点：一句话说到这个长度后，一旦遇到明显的能量低谷就先收句。
  ///
  /// 为什么需要它：只靠 [maxSegmentMs] 硬切，用户连续说话时必须等到上限才
  /// 见到字，体感就是「不跟手」。有了软切，句中的自然停顿（换气、逗号）就
  /// 是一个现成的边界，切在那里比切在第 6 秒的任意位置更安全。
  ///
  /// **0 = 关闭**。听译页与面对面页都打开。
  ///
  /// 面对面曾经刻意关掉它，理由是那边「一句 = 一个人说完一轮」，提前切会把一轮
  /// 拆成两半。改成手动按钮结束后，一轮的边界由用户划界，VAD 只负责切识别单元，
  /// 句中换气/逗号就是最好的切点 —— 关掉反而让出字等到上限才发生。
  final int softCutMs;

  /// 软切/硬切时留给下一段的重叠音频。
  ///
  /// 切点可能落在词中间，那半个字两边都听不全。留一小段重叠，让下一段重新
  /// 听到它，再由文本层（`stripRepeatedPrefix`）把重复前缀裁掉。
  final int overlapMs;

  /// 软切判据：当前帧能量低于「语音能量均值 × 该比例」就算一个自然边界。
  final double softCutRatio;

  /// 绝对阈值下限。安静环境下不许比这更灵敏，否则底噪会被当成语音。
  final double thresholdFloor;

  /// 阈值 = 噪声底 × 该倍数。
  final double noiseFactor;

  /// 连续多少帧超阈值才算「开始说话」。
  final int onsetFrames;

  /// 一句话（或一句话的尾巴）完成时回调。**在 [add]/[flush] 的调用栈里同步触发**，
  /// 所以回调里不要做重活，入队即可。
  ///
  /// [continued] 表示这一段**开头叠着上一段的尾巴**（软切 / 硬切留下的 [overlapMs]
  /// 音频）。只有这种段才可能在切点上出现「同一个字被识别两遍」，文本层的去重
  /// 必须据此放行 —— 自然停顿切出来的段没有重叠，两段前缀相同是用户真的重复说话，
  /// 裁掉就是吞字（实测把「你要快速死，给我！」裁成「死，给我！」）。
  void Function(Float32List segment, bool continued)? onSegment;

  int get _frameSamples => sampleRate * frameMs ~/ 1000;
  int get _hangoverFrames => math.max(1, hangoverMs ~/ frameMs);
  int get _prerollSamples => sampleRate * prerollMs ~/ 1000;
  int get _tailSamples => sampleRate * tailPadMs ~/ 1000;
  int get _minSamples => sampleRate * minSpeechMs ~/ 1000;
  int get _maxSamples => sampleRate * maxSegmentMs ~/ 1000;
  int get _softSamples => softCutMs <= 0 ? 0 : sampleRate * softCutMs ~/ 1000;
  int get _overlapSamples => overlapMs <= 0 ? 0 : sampleRate * overlapMs ~/ 1000;

  /// 还没凑够一帧的余量。
  final List<double> _pending = [];

  /// 未进入语音时滚动保留的预卷样本。
  final List<double> _pre = [];

  /// 当前这句已收下的样本（进入语音时先用预卷播种）。
  final List<double> _seg = [];

  bool _inSpeech = false;
  int _voiceRun = 0;
  int _silenceRun = 0;

  /// 当前这段的开头是不是上一段被切下来的尾巴（[overlapMs] 重叠）。
  /// 收句时随 [onSegment] 一起交出去，让文本层知道「这里允许去重」。
  bool _segHasOverlap = false;

  /// 当前句里「判定为语音」的样本数。
  ///
  /// 不能用 `_seg.length` 判最短句长 —— 那个数里混着 onset 前的预卷和收句时的
  /// hangover 静音，一次 150ms 的咳嗽加上 600ms 静音就能凑够 700ms，
  /// 被当成一句话送给 ASR。只有真的有声的样本数才算数。
  int _voicedSamples = 0;

  double _noise = 0;
  bool _noiseInit = false;

  /// 句中「有声帧」的能量均值（指数滑动）。软切拿它做基准：
  /// 只有明显低于这个值（换气、词间停顿）才算自然边界。
  double _speechRms = 0;

  /// 当前是否处于「一句话还没收尾」的状态（UI 用来显示「正在说话」）。
  bool get inSpeech => _inSpeech;

  /// 当前这句话已经攒了多少毫秒（UI 显示实时句长）。
  int get currentMs => _seg.length * 1000 ~/ sampleRate;

  /// 当前这句里「真正有声」的时长（毫秒）。
  ///
  /// 暂停时用它决定缓冲里的半句值不值得交出去：够 600ms 说明用户确实在说话，
  /// flush 成一条记录；不够的（咳嗽、碰麦、单个语气词）直接丢，
  /// 否则用户每暂停一次就多一条残句。
  int get pendingVoicedMs => _voicedSamples * 1000 ~/ sampleRate;

  /// 当前阈值（调试/测试用）。
  double get threshold => math.max(thresholdFloor, _noise * noiseFactor);

  // ---- 诊断计数（12-09 加）----
  //
  // 「说了话但一个字都不出」有三条完全不同的成因：麦克风没开（根本没有帧）、
  // 音频断流（帧停了）、灵敏度不够（有帧但 RMS 顶不到阈值 → 不切句）。
  // 用户在界面上看到的都是「不说话」，靠猜永远分不清。这组计数每 10 秒落一行
  // 日志，[peak] 与 [threshold] 一比就能定死是哪一条。
  //
  // 只是累加，没有内存分配，也不改变任何判定。
  int _statFrames = 0;
  double _statPeak = 0;
  int _statVoicedFrames = 0;
  int _statSegments = 0;
  int _statDropped = 0;
  /// 被丢弃的那一段里**最长**的有声时长（毫秒）。
  ///
  /// 只有计数没有长度，看到「弃=3」也判断不出是「用户真在说话但门槛太高」
  /// 还是「咳嗽碰麦」—— 这两个的正确处理完全相反（前者该降门槛，后者该忽略）。
  int _statDroppedMs = 0;

  /// 观测窗口内的 VAD 统计（读取后调 [resetStats] 开下一个窗口）。
  ({int frames, double peak, int voicedFrames, int segments, int dropped,
    int droppedMs, double threshold, double noise}) get stats => (
        frames: _statFrames,
        peak: _statPeak,
        voicedFrames: _statVoicedFrames,
        segments: _statSegments,
        dropped: _statDropped,
        droppedMs: _statDroppedMs,
        threshold: threshold,
        noise: _noise,
      );

  /// 只清计数，**不动**噪声底与当前句 —— 观测不能影响判定。
  void resetStats() {
    _statFrames = 0;
    _statPeak = 0;
    _statVoicedFrames = 0;
    _statSegments = 0;
    _statDropped = 0;
    _statDroppedMs = 0;
  }

  /// 喂一段 16k 单声道样本（-1..1）。
  void add(Float32List chunk) {
    for (var i = 0; i < chunk.length; i++) {
      _pending.add(chunk[i]);
    }
    _drainFrames(flush: false);
  }

  /// 录音结束：把余量当最后一帧处理，并把未收尾的句子发出去。
  void flush() {
    _drainFrames(flush: true);
    if (_inSpeech) _closeSegment(force: true);
    _pre.clear();
    _pending.clear();
  }

  /// 丢掉缓冲里的半句，但**保留已经收敛的噪声底**。
  ///
  /// 暂停时用：那句太短（咳嗽、碰麦）不值得送去识别，可噪声底是花了几百毫秒
  /// 才自适应出来的，`reset()` 会把它一起清掉 —— 继续之后头几帧等于重新猜阈值，
  /// 安静环境里容易把开头半个字吞掉。
  void discardPending() {
    _pending.clear();
    _pre.clear();
    _seg.clear();
    _inSpeech = false;
    _voiceRun = 0;
    _silenceRun = 0;
    _voicedSamples = 0;
    _speechRms = 0;
    _segHasOverlap = false;
  }

  /// 重置到初始状态（换一次录音会话时调用）。
  void reset() {    _pending.clear();
    _pre.clear();
    _seg.clear();
    _inSpeech = false;
    _voiceRun = 0;
    _silenceRun = 0;
    _noise = 0;
    _noiseInit = false;
    _voicedSamples = 0;
    _speechRms = 0;
    _segHasOverlap = false;
  }

  void _drainFrames({required bool flush}) {
    while (_pending.length >= _frameSamples) {
      final frame = _pending.sublist(0, _frameSamples);
      _pending.removeRange(0, _frameSamples);
      _processFrame(frame);
    }
    if (flush && _pending.isNotEmpty) {
      final frame = List<double>.of(_pending);
      _pending.clear();
      _processFrame(frame);
    }
  }

  void _processFrame(List<double> frame) {
    final rms = _rms(frame);

    // 第一帧只用来定噪声底：此时 _noise 还是 0，直接判语音会把稳态噪声
    // （空调、风扇）在开头 60ms 里误判成一整句。
    //
    // 但也不能照搬第一帧的值：如果用户一上来就说话，第一帧 RMS 有 0.2 左右，
    // 噪声底被顶到 0.2，阈值变成 0.6，之后整段都不算语音 —— 一句都切不出来。
    // 所以首帧采样值要被 thresholdFloor*2 夹一下。
    if (!_noiseInit) {
      _noise = math.min(rms, thresholdFloor * 2);
      _noiseInit = true;
      _pushPre(frame);
      return;
    }

    final voice = rms > threshold;
    _statFrames++;
    if (rms > _statPeak) _statPeak = rms;
    if (voice) _statVoicedFrames++;

    if (!_inSpeech) {
      if (voice) {
        _voiceRun++;
        if (_voiceRun >= onsetFrames) {
          _inSpeech = true;
          _silenceRun = 0;
          _seg
            ..clear()
            ..addAll(_pre);
          _pre.clear();
          _seg.addAll(frame);
          // onset 的**全部**确认帧都要计入语音样本。
          //
          // 原来只算最后这一帧，等于把前面 onsetFrames-1 帧（默认 2 帧 = 40 ms）
          // 白扔了。40 ms 看着少，但它正好卡在「短句到底算不算一句话」的门槛上：
          // 一句 440 ms 的「你好」被记成 400 ms，再被句尾 trim 一扣就落到
          // [minSpeechMs] 以下当噪声丢掉 —— 用户看到的就是「说了话，一个字没出」。
          _voicedSamples = frame.length * onsetFrames;
          _speechRms = rms;
        } else {
          _pushPre(frame);
        }
      } else {
        _voiceRun = 0;
        _updateNoise(rms);
        _pushPre(frame);
      }
      return;
    }

    // 已在句中
    _seg.addAll(frame);
    if (voice) {
      _silenceRun = 0;
      _voicedSamples += frame.length;
      _speechRms = _speechRms == 0 ? rms : _speechRms * 0.9 + rms * 0.1;
    } else {
      _silenceRun++;
      _updateNoise(rms);
      if (_silenceRun >= _hangoverFrames) {
        _closeSegment();
        return;
      }
    }
    // 软切：长度够了、且这一刻是句中能量低谷（换气 / 词间停顿）→ 就地收句。
    // 比硬切「到点随便砍一刀」更不容易砍在字中间，也把出字延迟从「等上限」
    // 压到「等第一个自然停顿」。
    if (_softSamples > 0 &&
        _seg.length >= _softSamples &&
        voice &&
        _speechRms > 0 &&
        rms < _speechRms * softCutRatio) {
      _closeSegment(continueSpeech: true);
      return;
    }
    if (_seg.length >= _maxSamples) _closeSegment(force: true, continueSpeech: true);
  }

  /// 收句。[force] 为 true 时整段发出（强制切 / 录音结束）；
  /// 否则按 hangover 扣掉句尾静音，只保留 [tailPadMs]。
  ///
  /// [continueSpeech] 表示「只是把长句切开，人还在说」：这时不能复位 `_inSpeech`，
  /// 否则下一帧会被当句首重新做 onset 判定，中间那段白丢；同时把最后
  /// [overlapMs] 塞进新句的开头，避免切点上的字两边都听不全。
  void _closeSegment({bool force = false, bool continueSpeech = false}) {
    // 这一段的开头是否叠着上一段的尾巴 —— 必须在重建 `_seg` 之前取。
    final overlapped = _segHasOverlap;
    var end = _seg.length;
    if (!force) {
      // 只扣到「静音长度 − tailPad」为止，句尾留一点静音给 ASR 收尾。
      final keepSilenceFrames = _tailSamples ~/ _frameSamples;
      final cutFrames = math.max(0, _silenceRun - keepSilenceFrames);
      final trimmed = end - cutFrames * _frameSamples;
      if (trimmed > 0) end = trimmed;
    }
    if (end >= _minSamples && _voicedSamples >= _minSamples) {
      final seg = Float32List.fromList(_seg.sublist(0, end));
      onSegment?.call(seg, overlapped);
      _statSegments++;
    } else {
      // 收出来但太短：当噪声丢掉。这类是「说了半句、一个字都没出」的常见成因
      // 之一，必须计数，否则用户问起来无从对账。同时记下有声时长，让日志能区分
      // 「差一点（380 ms）」和「根本没有声（60 ms）」。
      _statDropped++;
      final voicedMs = _voicedSamples * 1000 ~/ sampleRate;
      if (voicedMs > _statDroppedMs) _statDroppedMs = voicedMs;
    }
    if (continueSpeech) {
      final keep = math.min(_overlapSamples, _seg.length);
      final tail = keep > 0 ? _seg.sublist(_seg.length - keep) : const <double>[];
      _seg
        ..clear()
        ..addAll(tail);
      _voicedSamples = tail.length;
      _silenceRun = 0;
      _segHasOverlap = keep > 0;
      return;
    }
    _seg.clear();
    _inSpeech = false;
    _voiceRun = 0;
    _silenceRun = 0;
    _voicedSamples = 0;
    _speechRms = 0;
    _segHasOverlap = false;
  }

  void _pushPre(List<double> frame) {
    _pre.addAll(frame);
    final excess = _pre.length - _prerollSamples;
    if (excess > 0) _pre.removeRange(0, excess);
  }

  void _updateNoise(double rms) {
    if (!_noiseInit) {
      _noise = rms;
      _noiseInit = true;
    } else {
      _noise = _noise * 0.95 + rms * 0.05;
    }
  }

  static double _rms(List<double> frame) {
    var sum = 0.0;
    for (final v in frame) {
      sum += v * v;
    }
    return math.sqrt(sum / frame.length);
  }
}

/// 把 PCM16 小端字节转成 -1..1 的浮点样本。录音流直接给的就是这个格式。
Float32List pcm16ToFloat32(Uint8List bytes) {
  final n = bytes.length ~/ 2;
  final out = Float32List(n);
  final bd = ByteData.sublistView(bytes);
  for (var i = 0; i < n; i++) {
    out[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}
