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

  /// 一轮收尾用的 VAD 参数。
  ///
  /// hangover 是听译页（600ms）的两倍：面对面是短句轮流，说完通常会停一下等
  /// 对方反应或想一想，600ms 会把一句话劈成两半；1.2s 才等得到真正的句尾。
  /// 上限 15s 兜住「一直说不停」——ASR 的 mel 顶到 30s 之后的内容会直接丢。
  static const int hangoverMs = 1200;
  static const int maxSegmentMs = 15000;

  /// 点了麦克风却始终没出声：多久自动收回。
  ///
  /// 不收的话麦克风一直开着耗电，屏上也一直显示「正在听」，用户以为卡死了。
  static const Duration silenceTimeout = Duration(seconds: 10);

  /// 这一侧的固定标识（= [row] 的 right 值），UI 上区分左右。
  static bool isRight(String side) => side == right;

  /// 接外设时自动播报哪几轮：**两侧都播**。
  ///
  /// 早先只播对方那一轮（我说的译文本来是给对方听的，念进自己耳机像自说自话）。
  /// 但那是在「一人一只耳机、各听各的」的前提下才成立；实际用起来更多是
  /// 「手机放桌上、一个人戴耳机」或者单耳耳机换来换去，只播一半就会出现
  /// 「我这边没声音，以为坏了」。产品决定统一都念。
  ///
  /// 前提仍然是**必须接了外设**（见 `_autoSpeak`）：外放的声音会被同一台手机
  /// 的麦克风收进去，下一轮就变成自己念给自己听。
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
