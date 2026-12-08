import 'dart:math' as math;

import '../../core/app_state.dart';
import '../../core/languages.dart';

/// 面对面的一轮对话：谁在说、说的是哪种语言、译成哪种、落在哪一侧。
///
/// 单独抽出来是因为这一层最容易错（左右与源/目标的反转），而它又不碰录音和
/// 模型，可以直接单测。
class FaceTurn {
  FaceTurn._();

  static const String left = 'left';
  static const String right = 'right';

  /// 这一侧说话时「说的语言 / 译成的语言」。
  ///
  /// 面对面是双向的：我（左侧）说源语、译成目标语给对方听；对方（右侧）说
  /// 目标语、译回源语给我看。
  static ({String from, String to}) langs(String side, (String, String) pair) =>
      side == right ? (from: pair.$2, to: pair.$1) : (from: pair.$1, to: pair.$2);

  /// 识别文本 + 译文 → 对话行。右侧靠右，`src` 始终是**说话方的原话**。
  ///
  /// [lang] 是 `mt` 的语言，必须跟着行走：左侧行的译文是目标语、右侧行是源语。
  /// 播报时如果统一按「目标语」处理，右侧那行（中文译文）会拿英文音素表去合成，
  /// 结果是空的 —— 用户看到的就是「这句没有可播报的内容」。
  static ({bool right, String src, String mt, String lang}) row(
    String side,
    String src,
    String mt,
    String lang,
  ) =>
      (right: side == right, src: src, mt: mt, lang: lang);

  /// 切句与时长参数。
  ///
  /// 改版后「一轮」的边界由用户点按钮决定，VAD 只负责切**识别单元**，所以
  /// 三个切句参数全部与听译页对齐（见方案 3.2）：
  ///
  /// - [hangoverMs] 600：句尾静音判定。旧版是 1200，理由是「一句 = 一个人
  ///   说完一轮」，要等对方反应；现在一轮由按钮划界，1200 只会让每句多等
  ///   0.6 秒，出字延迟从约 2.1s 涨到 2.7s。
  /// - [maxSegmentMs] 12000：ASR 的 mel 顶到 30s 之后的内容会直接丢，留一半
  ///   余量给切点误差。
  /// - [softCutMs] 4000：说到 4 秒后遇到句中能量低谷（换气、逗号）就先收句。
  ///   旧版面对面刻意关掉它，原因是「提前切会把一轮拆成两半」——那条前提在
  ///   手动模式下已不成立，打开后出字明显更跟手。
  static const int hangoverMs = 600;
  static const int maxSegmentMs = 12000;
  static const int softCutMs = 4000;

  /// 点了麦克风却始终没出声：多久自动收回。
  ///
  /// 不收的话麦克风一直开着耗电，屏上也一直显示「正在听」，用户以为卡死了。
  static const Duration silenceTimeout = Duration(seconds: 10);

  /// 这一跳是否该判「他一直没开口」，也就是可以自动收回麦克风。
  ///
  /// 三个条件缺一不可。其中 [hadAudio] 最容易被漏掉，而它恰恰是**唯一能把
  /// 「用户没说话」和「麦克风根本没工作」分开的依据**：PCM 流死掉之后
  /// [inSpeech] 恒为 false、[hasText] 也恒为 false，和一个人闭着嘴不说在
  /// 状态上完全一样。少了这一条，用户对着一个已经哑掉的麦克风说十秒，等来
  /// 的结论是「没听到声音」—— 说反了，而且顺手遮住了本该做的恢复动作。
  static bool noSpeechAt({
    required bool hadAudio,
    required bool inSpeech,
    required bool hasText,
  }) =>
      hadAudio && !inSpeech && !hasText;

  /// 手动模式独有的兜底：忘点按钮时 5 分钟自动收尾。
  ///
  /// 不设上限的话，一路录下去既吃内存（每句 PCM 都要留在队列里等识别），
  /// 又会让用户一直等着一个永远不会自己到来的结果。
  static const Duration hardLimit = Duration(minutes: 5);

  /// 把逐句识别结果拼成整段文本。
  ///
  /// 中文直接相接；两侧都是拉丁字母/数字时补一个空格 —— VAD 软切会把
  /// "how are you" 切成 "how are" + "you"，不补空格就成了 "how areyou"。
  static String joinSegments(Iterable<String> parts) {
    bool latin(int c) =>
        (c >= 0x30 && c <= 0x39) || // 0-9
        (c >= 0x41 && c <= 0x5A) || // A-Z
        (c >= 0x61 && c <= 0x7A); // a-z

    final out = StringBuffer();
    for (final raw in parts) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (out.isNotEmpty) {
        final prev = out.toString();
        if (latin(prev.codeUnitAt(prev.length - 1)) && latin(t.codeUnitAt(0))) {
          out.write(' ');
        }
      }
      out.write(t);
    }
    return out.toString();
  }

  /// 浮层右上角的计时文案：mm:ss。
  static String clock(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// 录音波形第 [index] 根柱子在动画时刻 [t]（0..1 循环）的高度系数。
  ///
  /// 峰值恰好 1.0 —— 也就是原型给的基准高度，不会把浮层（高度写死 32/20）
  /// 撑高；谷值 0.4。
  ///
  /// 相位按 `index * 0.13` 错开：不错开的话所有柱子同步上下，看起来像整块
  /// 在呼吸，而不是「在收音」。
  static double barScale(double t, int index) {
    final phase = (t + index * 0.13) % 1.0;
    return 0.70 + 0.30 * math.sin(2 * math.pi * phase);
  }

  /// 这一侧的固定标识（= [row] 的 right 值），UI 上区分左右。
  static bool isRight(String side) => side == right;

  /// 自动播报哪几轮：**两侧都播**。
  ///
  /// 早先只播对方那一轮（我说的译文本来是给对方听的，念进自己耳机像自说自话）。
  /// 但那是在「一人一只耳机、各听各的」的前提下才成立；实际用起来更多是
  /// 「手机放桌上、一个人戴耳机」或者单耳耳机换来换去，只播一半就会出现
  /// 「我这边没声音，以为坏了」。产品决定统一都念。
  ///
  /// **不要求接耳机**：面对面是收麦之后才播，麦克风已关，外放不会被录进下一轮
  /// （见 `FacePage._autoSpeak`）。这里只决定「播哪几轮」，不再参与外设判断。
  static bool shouldAutoSpeak(String side) => true;

  /// 历史条目的摘要：面对面是双向对话，语言对用双箭头。
  static String summary(HistoryEntry entry, {required bool isEn}) =>
      summaryOf((entry.srcLang, entry.tgtLang), isEn: isEn);

  static String summaryOf((String, String) pair, {required bool isEn}) {
    final a = _label(pair.$1, isEn);
    final b = _label(pair.$2, isEn);
    return '$a⇄$b';
  }

  static String _label(String code, bool isEn) {
    final l = Languages.fallback.where((e) => e.code == code);
    if (l.isEmpty) return code;
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return isEn ? l.first.en : l.first.zh;
  }
}
