import 'dart:async';

/// 同传听译的自动播报队列。
///
/// 为什么不是「每句都排队」：TTS 合成一句要 1~2s、念出来再 3~5s，而用户可以
/// 一直说。句子只进不出，耳机里的声音就会越落越远 —— 听到的是半分钟前那句，
/// 而且永远追不上（和 [ListenQueue] 是同一个道理）。
///
/// 所以这里只有一个**待播槽位**：正在念的时候又来了新句子，就覆盖掉还没念的
/// 那句，念完当前这句直接跳最新的。丢的是中间几句，保的是「耳机里的声音跟得
/// 上屏幕」。
///
/// 抽成独立类是为了能单测：真正调用它的是 ListenPage 的 State，那里绑着录音
/// 插件、ASR 会话和 TTS 引擎，widget 测试起不来。
class ListenSpeak {
  ListenSpeak(this._speak);

  /// 实际发声的闭包。签名里不带 TtsOutcome，是为了让这里不依赖 TTS 引擎，
  /// 测试里塞一个受控的 Future 就能验证「覆盖 / 串行」两种行为。
  ///
  /// [tag] 是这句对应的气泡 id，原样透传给 TTS：UI 靠它点亮「正在念的那一条」。
  final Future<void> Function(String text, String lang, Object? tag) _speak;

  String? _text;
  String? _lang;
  Object? _tag;
  bool _draining = false;

  /// 有待播的句子（正在念的那句不算）。
  bool get hasPending => _text != null;

  /// 有一句在念，或者有句子在等。
  bool get busy => _draining || _text != null;

  /// 提交一句译文。
  ///
  /// [text] 是译文，「—」这种占位符直接忽略 —— 别把破折号念出来。
  /// [tag] 是这条气泡的 id（可空），跟着句子一起排队，不会被后来的句子顶掉。
  void submit(String text, String lang, [Object? tag]) {
    final t = text.trim();
    if (t.isEmpty || t == '—') return;
    _text = t;
    _lang = lang;
    _tag = tag;
    // 已经有一个 drain 在跑，它会自己接着取新值；再起一个就会两句同时发声。
    if (_draining) return;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    _draining = true;
    try {
      while (_text != null) {
        final t = _text!;
        final l = _lang ?? 'en';
        final g = _tag;
        // 先清空再念：这样念的这段时间里新来的句子能落进槽位，被下一轮取走。
        _text = null;
        _tag = null;
        try {
          await _speak(t, l, g);
        } catch (_) {
          // 单句播报失败（资源包缺失 / 音素表缺语言）不该卡住后面几句。
        }
      }
    } finally {
      _draining = false;
    }
  }

  /// 丢掉还没念的那句（离开页面、切语言时用）。正在念的那句不打断，
  /// 由调用方决定要不要 [stop]。
  void clear() {
    _text = null;
    _tag = null;
  }
}
