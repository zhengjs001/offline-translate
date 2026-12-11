import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device_tier.dart';
import '../../core/diag.dart';
import 'kokoro_tts_engine.dart';
import 'pcm_utils.dart';
import 'supertonic_tts_engine.dart';
import 'system_tts.dart';
import 'tts_router.dart';

/// 建 TTS 会话后的内存上限（`phys_footprint`，MB）。
///
/// **按整机物理内存折算，不能写死**。这个数原来固定 1850，是按 iPhone XS
/// （3779 MB）测的；12-09 在 iPhone 12（3683 MB，反而小 96 MB）上 2070 就被
/// SIGKILL（JetsamEvent 12-09 12:26:43：Runner 1578 MB 常驻、系统可用只剩
/// 38 MB）。同一台机器上 1938 还能活三分钟，所以真正危险区在 1950 往上。
///
/// 取 XS 实测线（1850，此时 1854 只能活几秒）反推比例 0.49，再留一档余量到
/// 0.46：XS → 1738、iPhone 12 → 1694、iPhone 16 Pro（≈7800）→ 3588。
/// **不按屏幕尺寸、按物理内存** —— 大屏机不一定内存大。
///
/// **平台说明**：`diagFootprintMb` 在安卓/桌面返回 -1，取不到读数时一律放行 ——
/// 安卓那边另有 `minRamMb` 按整机内存判，不靠这个数。
int _ceilingFor(int? totalRamMb) {
  // 读不到总内存时退回旧值：宁可保守一点，也别把播报永久关掉。
  if (totalRamMb == null || totalRamMb <= 0) return 1850;
  final scaled = (totalRamMb * 0.46).round();
  // 下限 1400：再小的机器（3 GB）本来就跑不动语音页，卡太死只会让全部静音。
  return scaled < 1400 ? 1400 : scaled;
}

/// 现在还能不能建 TTS 会话。[needMb] 是即将加载的引擎的**峰值**增量（不是稳态）。
///
/// 两端问的问题不一样（2026-12-10 定稿，见 13-语音播报方案）：
/// - **iOS**：判「用了多少」—— `phys_footprint + 增量 ≤ 整机 × 0.46`；
/// - **安卓**：判「还剩多少」—— `availMem − threshold ≥ 增量 + 200`。
///
/// 安卓没有 `phys_footprint` 等价物：`Debug.MemoryInfo.totalPss` 是本进程 PSS，
/// 和 iOS 的 footprint 不同口径，且漏掉 mmap 的模型文件页；真正决定「会不会被
/// LMK 杀掉」的是整机可用内存与阈值的差值 —— 这正是 kernel 自己用的判据。
///
/// 读不到读数时返回 true：宁可试一次，也别因为通道异常把播报永久关掉。
Future<bool> _ttsMemOk(int needMb) async {
  if (defaultTargetPlatform == TargetPlatform.android) {
    final mi = await DeviceProbe.androidMemInfo();
    if (mi == null) return true; // 老 ROM / 通道异常：恒放行
    // +200 是留给解码抖动与音频缓冲的余量，不是拍脑袋：安卓 alloc 之后到真正
    // 触碰内存页之间还有一段窗口，卡在阈值线上会在播第一句时被 LMK 收走。
    final left = mi.availMb - mi.thresholdMb;
    if (left >= needMb + 200) return true;
    await diagLog('tts: 跳过建会话（安卓可用 ${mi.availMb}MB − 阈值 '
        '${mi.thresholdMb}MB = ${left}MB < 需要 ${needMb + 200}MB）');
    return false;
  }
  final fp = await diagFootprintMb();
  if (fp < 0) return true;
  final ceiling = _ceilingFor(await _totalRamMb());
  if (fp + needMb <= ceiling) return true;
  await diagLog('tts: 跳过建会话（footprint=${fp}MB + 需要 ${needMb}MB '
      '> ${ceiling}MB）');
  return false;
}

/// 整机物理内存（MB），只读一次。
///
/// 走 [DeviceProbe] 而不是自己发通道：同一个数在资源页判「这包能不能下」时
/// 也用它，两处口径必须一致（iOS 是真实物理内存，安卓是 kernel 预留后的值）。
int? _ramCache;
bool _ramProbed = false;
Future<int?> _totalRamMb() async {
  if (_ramProbed) return _ramCache;
  _ramProbed = true;
  _ramCache = await DeviceProbe.totalRamMb();
  return _ramCache;
}

/// 两个引擎建会话的增量（MB），只用于上面的预算。
///
/// Kokoro 的 646 是 12-09 09:36 真机量的（86.9 MB 模型 + 2 MB `zh_g2p.json`
/// 解析出的 Dart 堆 + 并发加载的堆膨胀）。
///
/// Supertonic 的 400 是**稳态增量**，12-09 12:23 反解验证过：那一刻
/// `TTS 就绪 1938` 的构成是 `117(基线) + 883(MT int8) + 823(ASR) + 115(TTS)`，
/// 随后 TTS 长到 207 就不再动了。**别被 12:22:57 那次 `989 → 1938` 的 +949
/// 骗了** —— 那段时间 ASR 也在同时 mmap（12:22:54 开加载、12:23:02 就绪），
/// 949 里 823 是 ASR 的。
const int _kKokoroMb = 650;
const int _kSupertonicMb = 400;

/// 播报结果：UI 据此决定提示什么，不在这里弹 toast。
enum TtsOutcome {
  /// 合成并开始播放
  playing,

  /// 资源包没下载 / 加载失败
  noModel,

  /// 包是好的，但**内存闸门**没放行（[TtsOutcome.noModel] 的近邻，必须分开）。
  ///
  /// 12-09 真机踩过：听译页里 ASR + MT 常驻已经把 footprint 顶到 1760~1820，
  /// 叠加 Supertonic 的 400 必然越线，于是每句都被闸门拦下，而闸门当时复用的
  /// 是 `noModel` —— 界面弹出「请先下载 TTS 资源包」，用户看着资源页上
  /// 「已下载 100%」完全无从下手。包在不在和内存够不够是两件事，文案不能共用。
  noMemory,

  /// 语种本身有引擎，但这台设备**没装对应的系统发音人**（`th` / `ms` 在 iOS 上）。
  ///
  /// 和 [TtsOutcome.unsupported] 的区别是「能修」：用户去「设置 → 辅助功能 →
  /// 朗读内容 → 声音」装上该语种后，同一个按钮就能出声，所以文案要指路，
  /// 不能笼统说「暂不支持」。和 [TtsOutcome.noMemory] 更不能混 —— 内存不足时
  /// 让用户去装发音人是白跑一趟。
  noVoice,

  /// 文本里没有可读内容，或该语种的引擎还没接入
  unsupported,

  /// 引擎忙（上一句还在合成）
  busy,

  /// 合成或播放抛异常
  failed,

  /// 合成途中被 [TtsService.stop] 打断：结果已作废，不出声。
  /// 单次 `session.run` 内部无法中断，所以「停」最快也要等当前段
  /// （几十~几百毫秒）跑完，再按代次丢弃结果。
  stopped,
}

/// 一次播报请求的身份：念的什么字 + 调用方给的身份标签。
///
/// 为什么不能只用文本标识「哪一条在播」：同传里同一句话连着说两遍很常见
/// （截图里两条一模一样的 "We go to home to eat."），按文本匹配会让**两条
/// 气泡同时变成波形、同时被禁点**，用户看到的就是「两个一起播」。
/// 文本只适合「屏幕上这句话唯一」的场景（文字页、历史卡片的单行播报）。
class TtsUtterance {
  const TtsUtterance(this.text, this.tag);

  /// 实际送去合成的文本。
  final String text;

  /// 调用方给的身份（听译页用气泡 id）。null 表示没给，只能退回按文本匹配。
  final Object? tag;

  @override
  String toString() => 'TtsUtterance($tag, "$text")';
}

/// TTS 的门面：懒加载「中文引擎 + 播放器」，对外只留 speak / stop。
///
/// 引擎分工固定为「按语种自动路由」，用户不选引擎：
/// - `zh` → [KokoroTtsEngine]（Kokoro-82M int8，91 MB）
/// - 其余 31 种 → [SupertonicTtsEngine]（Supertonic-3，380 MB）
/// - 剩下 27 种 → 不支持
///
/// 合成在端侧跑，一句话几百毫秒到数秒，所以调用方要给等待反馈；
/// 这里不做队列——口语场景里新的一句应该打断旧的，而不是排队念完。
class TtsService {
  TtsService._();

  static final TtsService instance = TtsService._();

  /// 中文引擎（Kokoro-82M int8）。
  ///
  /// 2026-12-05 从 MeloTTS 换过来：MeloTTS 的语音内噪声底（6–8 kHz）比 Kokoro
  /// 高 7 dB，用户反复反馈的「沙沙」就是它，属于模型代差，DSP 调不动。
  /// 详见 [KokoroTtsEngine] 的类注释。
  final KokoroTtsEngine _zh = KokoroTtsEngine();

  /// 多语种引擎（Supertonic-3）。
  final SupertonicTtsEngine _st = SupertonicTtsEngine();

  /// 播放器**延迟到真的要播时**才建。
  ///
  /// `AudioPlayer()` 一构造就会去 `xyz.luan/audioplayers.global` 通道 init，
  /// 在没有插件的环境（widget / golden 测试）直接抛 MissingPluginException。
  /// 页面现在会预热 TTS，如果构造时就建播放器，连「只是进了一下听译页」的
  /// golden 用例都会挂。
  AudioPlayer? _playerOrNull;
  AudioPlayer get _player => _playerOrNull ??= AudioPlayer();

  Object? _lastError;

  /// 正在播报的那一句；null 表示没在播。
  ///
  /// UI 靠它做两件事：把对应那条气泡的喇叭换成跳动波形、并**禁掉点击**
  /// （播放中再点是重复播报，用户要的是「点了在播就别让我点了」）。
  ///
  /// 身份用 [TtsUtterance.tag]（听译页传气泡 id），**不是文本** —— 同传里
  /// 「我们回家吃饭」连着出现两条很平常，按文本匹配会两条一起亮、一起禁点。
  /// 没传 tag 的调用点（文字页、历史卡片）退回按文本比，那里同屏必唯一。
  final ValueNotifier<TtsUtterance?> speaking = ValueNotifier<TtsUtterance?>(null);

  /// 正在**合成**（还没出声）的那一句；null 表示没有合成任务。
  ///
  /// 和 [speaking] 分开是因为这两段体验完全不同：合成一句话要几百毫秒到
  /// 数秒，这段时间如果按钮毫无变化，用户会判定「点了没反应 / 语音坏了」。
  /// UI 拿它在原位置转一个小圈，出声后再切成波形。
  final ValueNotifier<TtsUtterance?> preparing = ValueNotifier<TtsUtterance?>(null);

  /// 这条气泡现在是不是「在播 / 在合成」。
  ///
  /// 只要**任意一侧**带了身份，就只认身份、绝不退回文本 —— 退回就会重现
  /// 「同一句两条一起亮」。只有两边都没给身份（文字页、历史卡片这类同屏必
  /// 唯一的场景）才按文本比。
  static bool matches(
    TtsUtterance? active, {
    required String text,
    Object? tag,
  }) {
    if (active == null) return false;
    if (tag != null || active.tag != null) return identical(active.tag, tag);
    return text.isNotEmpty && active.text == text;
  }


  /// 播放结束的兜底定时器（按时长算，不依赖播放器事件）。
  Timer? _endTimer;

  /// 音频会话是否已经配过。
  ///
  /// Android 默认 `USAGE_MEDIA` + `AUDIOFOCUS_GAIN` 本来就能出声，但**录过音之后**
  /// 音频模式有概率留在 `MODE_IN_COMMUNICATION`，媒体流会被路由到听筒/通话流，
  /// 用户听到的就是「点了没反应」。显式声明一次会话配置能把路由拉回来；
  /// iOS 侧同时把 category 设成 playback，避免静音键把播报吃掉。
  bool _ctxApplied = false;

  bool get isReady => _zh.isLoaded || _st.isLoaded;
  bool get isBusy => _zh.isBusy || _st.isBusy;
  Object? get lastError => _lastError;

  /// 会话配置：把播放通道拉回「媒体 + 系统路由」。
  ///
  /// **只配一次**，播报过程中绝不再动。`setAudioContext` 改的是**进程级**
  /// 音频会话（Android 动 `AudioManager` 焦点，iOS 动 `AVAudioSession` 的
  /// category），重设的瞬间会把正在工作的 `AudioRecord` 打断 —— 同传听译是
  /// 「一边说话一边听译文」，每一句都重设一次，就等于每句都把录音掐掉。
  ///
  /// 加过一版「每句前 `force: true` 重设」，用来解决「音频模式被别的 App 改掉
  /// 后拉不回来」。结果是播报那 2~4 秒完全录不到音，属于修 A 引出 B。
  /// 现在只在 [_play] 两条播放路径都失败时才 force 一次 —— 那时候反正没声音，
  /// 重设不会打断任何正在播的东西，也不会影响录音（那时已经不指望它了）。
  ///
  /// [force] 为 true 时无条件重设，仅供播放失败的兜底使用。
  Future<void> _applyAudioContext({bool force = false}) async {
    if (_ctxApplied && !force) return;
    _ctxApplied = true;
    try {
      await _player.setAudioContext(AudioContext(
        // Android：**不申请音频焦点**（audioFocus: none）。
        //
        // `AudioContextConfig` 的 `duckOthers` 会被翻译成 `gainTransientMayDuck`，
        // 也就是每播一句都向 AudioManager 申请一次瞬时焦点。在同传场景里这次
        // 请求会让系统重新评估选路，正在录的 `AudioRecord` 直接变死流 ——
        // 设备日志里「每说一句就 mic recover 一次」就是它造成的，四句之后把
        // 重建额度耗光，界面停在「已暂停」。
        //
        // 压低别人的音乐只是礼貌，不值得拿录音去换：念译文比 duck 优先。
        android: const AudioContextAndroid(
          audioMode: AndroidAudioMode.normal,
          stayAwake: false,
          contentType: AndroidContentType.speech,
          usageType: AndroidUsageType.media,
          audioFocus: AndroidAudioFocus.none,
        ),
        // iOS 保持原样：同时录 + 放必须用 playAndRecord，`playback` 会让录音失败。
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playAndRecord,
          options: const {AVAudioSessionOptions.duckOthers},
        ),
      ));
    } catch (e) {
      // 配置失败不该让整句播报失败，退回默认会话继续播。
      _lastError = e;
    }
  }

  /// 按脚本猜语言：假名→ja、天城文→hi、汉字→zh，其余按拉丁系默认 en。
  ///
  /// 拉丁系（en/es/fr/it/pt）光看字形分不出来，这时候要靠调用方传 [lang]
  /// ——听译页知道当前语言对，比猜准得多。
  static String detectLang(String s) {
    var kana = 0, han = 0, deva = 0;
    for (final r in s.runes) {
      if (r >= 0x3040 && r <= 0x30FF) {
        kana++;
      } else if (r >= 0x4E00 && r <= 0x9FFF) {
        han++;
      } else if (r >= 0x900 && r <= 0x97F) {
        deva++;
      }
    }
    if (kana > 0) return 'ja';
    if (deva > 0) return 'hi';
    if (han > 0) return 'zh';
    return 'en';
  }

  /// 播报一段文字。路由见 [ttsRouteFor]，用户不选引擎。
  ///
  /// [lang] 不传就按脚本猜；拉丁系语言建议由调用方传入（听译页有语言对）。
  /// [voice] 只对中文引擎有效，不传就用默认音色。
  /// [speed] 目前没有引擎支持变速，保留签名给后续 Supertonic 用。
  /// 「停」的代次：每次 [speak] 自增，[stop] 也自增。
  /// 合成是异步的，stop 之后仍在跑的那次合成回来时靠它作废，避免
  /// 「按了停又自己响起来」。
  int _gen = 0;

  Future<TtsOutcome> speak(
    String text, {
    String? lang,
    String? voice,
    double speed = 1.0,
    Object? tag,
  }) async {
    final content = text.trim();
    if (content.isEmpty) return TtsOutcome.unsupported;
    final l = lang ?? detectLang(content);
    if (isBusy) return TtsOutcome.busy;

    // 从这里到出声之前，UI 都要显示「合成中」。放在 isBusy 判断之后：
    // 上一句还在合成时直接返回 busy，不该把按钮点亮。
    final utter = TtsUtterance(content, tag);
    preparing.value = utter;
    final gen = ++_gen;
    final sw = Stopwatch()..start();
    var outcome = TtsOutcome.failed;
    try {
      // 先用异步版探一次清单：同步版在**首次**播报时可能还没探过，`th` / `ms`
      // 会被误判成 unsupported，白白丢掉一次出声机会（见 [SystemTts.ensureProbed]）。
      switch (await resolveTtsRouteAsync(l)) {
        // iOS 第一层就命中（见 [resolveTtsRoute]）：系统发音人在系统进程里跑，
        // 对本进程零内存，首字约 100 ms，连 ONNX 会话都不用建。
        case TtsRoute.system:
          outcome = await _speakViaSystem(content, lang: l, tag: tag, gen: gen, direct: true);
        case TtsRoute.zh:
          outcome = await _speakViaKokoro(content, tag: tag, voice: voice, gen: gen);
        case TtsRoute.multi:
          outcome = await _speakViaSupertonic(content, l,
              tag: tag, voice: voice, speed: speed, gen: gen);
        case TtsRoute.unsupported:
          outcome = TtsOutcome.unsupported;
      }
    } catch (e) {
      _lastError = e;
      outcome = TtsOutcome.failed;
    } finally {
      // 按「是不是我刚挂上去的那一个」比，不能按文本比：同一句话连着播两次时，
      // 前一次收尾会把后一次刚点亮的转圈态清掉。
      if (identical(preparing.value, utter)) preparing.value = null;
    }
    // 「合成要多久才出声」必须留证：它和 ASR 抢同一个主 isolate，同传里字幕
    // 卡住的那几秒经常就是它。只在真播出来时记，避免失败分支刷屏。
    if (outcome == TtsOutcome.playing) {
      final brief = content.length > 24 ? '${content.substring(0, 24)}…' : content;
      unawaited(diagLog('tts: 起播 ${sw.elapsedMilliseconds}ms "$brief"'));
    }
    return outcome;
  }

  /// 中文走 Kokoro。
  ///
  /// 没有备用中文引擎了（MeloTTS、MOSS 都已退役），所以这里要把「为什么播不了」
  /// 区分清楚：
  /// - 平台不在支持范围（web / 桌面）→ [TtsOutcome.unsupported]
  /// - 机型内存不够 → [TtsOutcome.noMemory]（包在，只是放不下）
  /// - 包没下 / 建会话失败 → [TtsOutcome.noModel]
  ///
  /// **不做 [PcmUtils.polishVitsVoice]**：那套（压 250 Hz、切 10.5 kHz）是给
  /// MeloTTS 修的 —— 它 `resampling_rate` 只有 22050，11 kHz 以上全是从 22.05k
  /// 上采样留下的镜像。Kokoro 是 24 kHz 原生合成，带宽本来就是 `12 kHz`，
  /// 套上去只会把正常的高频切掉、听感变闷。
  Future<TtsOutcome> _speakViaKokoro(
    String content, {
    Object? tag,
    String? voice,
    required int gen,
  }) async {
    if (!KokoroTtsEngine.isPlatformSupported) return TtsOutcome.unsupported;
    if (!await KokoroTtsEngine.isAvailable()) return TtsOutcome.noModel;
    // 已经建过就直接用；没建过才看内存 —— 不能因为「现在紧了」把已驻留的会话
    // 连带废掉，那等于每句都要重来。
    if (!_zh.isLoaded && !await _ttsMemOk(_kKokoroMb)) {
      return _speakViaSystem(content, lang: 'zh', tag: tag, gen: gen);
    }
    if (!await _zh.ensureLoaded()) return TtsOutcome.noModel;

    _lastError = null;
    final pcm = await _zh.synthesize(content);
    if (gen != _gen) return TtsOutcome.stopped;
    if (pcm == null || pcm.isEmpty) return TtsOutcome.noModel;
    // 峰值已在引擎里抬到 0.9，这里再走一次 normalize 是幂等的（gain ≤ 1 时原样返回）。
    return _playPcm(pcm.samples, pcm.sampleRate, content, tag: tag);
  }

  /// 其余 31 种走 Supertonic-3。
  ///
  /// [speed] 传 1.0（默认）时按引擎推荐的 1.05 走 —— 1.0 在这里的语义是
  /// 「没指定语速」，不是「精确原速」；调低到 1.05 以下反而会听出拖音。
  Future<TtsOutcome> _speakViaSupertonic(
    String content,
    String lang, {
    Object? tag,
    String? voice,
    double speed = 1.0,
    required int gen,
  }) async {
    if (!await SupertonicTtsEngine.isAvailable()) return TtsOutcome.noModel;
    if (!_st.isLoaded && !await _ttsMemOk(_kSupertonicMb)) {
      return _speakViaSystem(content, lang: lang, tag: tag, gen: gen);
    }
    if (!await _st.ensureLoaded()) return TtsOutcome.noModel;

    _lastError = null;
    final pcm = await _st.synthesize(
      content,
      lang: lang,
      voice: voice ?? SupertonicTtsEngine.defaultVoice,
      speed: speed == 1.0 ? SupertonicTtsEngine.defaultSpeed : speed,
    );
    if (gen != _gen) return TtsOutcome.stopped;
    if (pcm == null || pcm.isEmpty) return TtsOutcome.noModel;
    return _playPcm(pcm.samples, pcm.sampleRate, content, tag: tag);
  }

  /// 交给**系统发音人**。两条进入路径语义不同，用 [direct] 区分：
  ///
  /// - `direct: true` —— 第一层就选中它（iOS 有发音人）。这时「播不出来」
  ///   只能是通道异常或没装发音人，**不该**说「内存不足」；
  /// - `direct: false` —— 神经引擎的内存闸门没放行，这里是兜底。安卓通道没实现，
  ///   要保持加通道之前的行为（只显示文字 + 「内存不足」），不能说成「没发音人」。
  ///
  /// 4 GB 机型上语音页里 ASR（约 830 MB）+ MT int4（约 633 MB）已经在册，总计
  /// 约 1580 MB，而闸门是 1694 MB —— Supertonic 的 400 MB 无论怎么排都塞不进去，
  /// 让 MT 让位又会让下一句翻译多等 3 秒重建（同传场景里等于每句都卡）。
  /// 系统发音人跑在系统进程里，零内存成本、首字延迟约 100 ms，是这个约束下
  /// 唯一还能出声的选择。音色差一档，但「有声音」比「只有文字」重要。
  ///
  /// 结束信号：原生 `onDone` 为主，[SystemTts.estimateMs] 的定时器兜底 ——
  /// 被打断或通道异常时回调可能丢，丢了气泡会一直转圈。
  Future<TtsOutcome> _speakViaSystem(
    String content, {
    required String lang,
    Object? tag,
    required int gen,
    bool direct = false,
  }) async {
    if (!await SystemTts.isAvailable()) {
      // 安卓侧还没实现这个通道：保持加通道之前的行为（只显示文字 + 提示）。
      // 但如果是第一层就选中了 system，说明平台判错了，按「不支持」更诚实。
      return direct ? TtsOutcome.unsupported : TtsOutcome.noMemory;
    }
    final id = await SystemTts.speak(content, lang: lang);
    // -1 = 原生拿不到该语种的发音人。**这条必须单独判**：旧代码把它当 bool
    // false 混进「内存不足」，用户会去清理后台，而真正该做的是去系统设置装声音。
    if (id == SystemTts.noVoice) return TtsOutcome.noVoice;
    if (id <= 0) return direct ? TtsOutcome.failed : TtsOutcome.noMemory;
    await diagLog(direct
        ? 'tts: 系统发音人 lang=$lang（第一层命中，零内存）'
        : 'tts: 内存放不下，改用系统发音人 lang=$lang');
    SystemTts.onDone(() {
      if (gen != _gen) return;
      _markSilent();
    });
    speaking.value = TtsUtterance(content, tag);
    _playStartedAt = DateTime.now();
    _endTimer?.cancel();
    _endTimer = Timer(
      Duration(milliseconds: SystemTts.estimateMs(content, lang) + 800),
      () {
        if (gen != _gen) return;
        _markSilent();
      },
    );
    return TtsOutcome.playing;
  }

  /// 两个引擎共用的「归一化 → 滤直流 → 首尾淡变 → 出 WAV → 播放 → 计时复位」。
  ///
  /// 归一化按各自引擎的实测峰值做（Melo 0.13 / Supertonic 0.31~0.41），
  /// 统一抬到 0.9：不归一的话，英文那台听起来比中文轻一截，同一段对话里
  /// 音量忽大忽小比「不够响」更难受。
  Future<TtsOutcome> _playPcm(
    Float32List samples,
    int sampleRate,
    String content, {
    Object? tag,
    double maxGain = 6.0,
  }) async {
    await _applyAudioContext();
    final normalized = PcmUtils.normalizeForPlayback(samples, maxGain: maxGain);
    // 归一化去直流会把首尾静音平移成一条恒定直流（中文实测尾部 1 秒
    // 每个样本都是 −0.059），功放被它偏置着，播放一结束直流突然撤掉
    // 就是收尾那声「噗」。先真正滤掉直流，再在两端做淡变。
    final dcFree = PcmUtils.removeDcOffset(normalized, sampleRate: sampleRate);
    final shaped = PcmUtils.applyEdgeFade(dcFree, sampleRate: sampleRate);
    final wav = PcmUtils.toWav(shaped, sampleRate: sampleRate);
    await _player.stop();
    _markSilent();
    // **不要**在这里重设音频上下文。`setAudioContext` 是进程级的，
    // 重设的一瞬间会打断正在录的 AudioRecord —— 用户一边说话一边听译文时，
    // 表现就是「播报那几秒完全没录到」。兜底挪进 [_play]：只有真的播不出
    // 来才 force 一次。
    await _play(wav);
    // 播报中：UI 把这条气泡的喇叭换成波形并禁掉点击。
    speaking.value = TtsUtterance(content, tag);
    _playStartedAt = DateTime.now();
    // 播放结束靠时长自己算，不依赖 onPlayerComplete —— 上一句被 stop 打断时
    // 那个事件会迟到，正好把下一句的状态清掉，屏幕上就闪一下。
    final ms = shaped.length * 1000 ~/ sampleRate;
    _endTimer?.cancel();
    _endTimer = Timer(Duration(milliseconds: ms + 200), _markSilent);
    return TtsOutcome.playing;
  }

  /// 本次播报的起点，只用于日志（念了多久）。
  DateTime? _playStartedAt;

  void _markSilent() {
    _endTimer?.cancel();
    _endTimer = null;
    if (speaking.value == null) return;
    final t = _playStartedAt;
    speaking.value = null;
    _playStartedAt = null;
    // 「播报占了几秒」要和 `listen: 出字` 对齐看：如果每句译文都恰好在这几秒
    // 之后才上屏，说明是识别被播报挡住；如果只是晚一点点，那就是翻译太慢。
    if (t != null) {
      unawaited(diagLog(
          'tts: 播报结束 ${DateTime.now().difference(t).inMilliseconds}ms'));
    }
  }

  /// 先走内存字节，失败再落临时文件重试。
  ///
  /// 少数设备（尤其定制 ROM）的 MediaPlayer 对 `setSourceBytes` 写出的缓存文件
  /// 拿不到读权限，直接抛异常；换成 App 私有目录下的真实文件就正常。
  /// 一个短句的 WAV 只有几百 KB，多一次写盘不影响体感。
  Future<void> _play(Uint8List wav) async {
    try {
      await _player.play(BytesSource(wav));
      return;
    } catch (e) {
      _lastError = e;
    }
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/tts_say.wav');
    await f.writeAsBytes(wav, flush: true);
    try {
      await _player.play(DeviceFileSource(f.path));
    } catch (e) {
      _lastError = e;
      // 两条路都播不出来：多半是音频会话被录音 / 通话 / 别的 App 改掉了。
      // 只有走到这一步才动全局会话 —— 现在反正没有声音，重设不会打断
      // 正在播的东西；这一步也不能再失败一次，所以不 catch。
      await _applyAudioContext(force: true);
      await _player.play(DeviceFileSource(f.path));
    }
  }

  /// 预热：进翻译页就把当前语种对应的会话建起来，别等用户点喇叭才开始转。
  ///
  /// 只预热**当前语种**那一台。两台同时驻留是 612 MB 权重，虽然门槛定在 6 GB，
  /// 但多数用户一整个会话只用一种语言，没必要为「可能切语种」先付这笔钱。
  /// 真切换时另一台在首次播报里建会话（1~3 s），这段时间 UI 有转圈。
  /// 失败静默，真正点播报时 `speak` 会用同一套判断给出提示。
  Future<void> warmUp({String? lang}) async {
    try {
      // **发音人清单必须先探，且不能写成某个 case 的分支。**
      //
      // 原来它只写在下面 `case TtsRoute.system:` 里，而「能不能进那个 case」
      // 又取决于清单探没探过 —— 端侧没模型的 `th` / `ms` 会先判成
      // `unsupported` 直接 return，于是 `voiceLangs()` 在生产里**一次都没跑过**，
      // 用户点泰语喇叭只会看到「该语种暂不支持语音播报」。探完再判，死循环
      // 才解得开（`ensureProbed` 幂等，探过之后是一次同步返回）。
      await SystemTts.ensureProbed();
      // 语音页里 ASR + MT 已经在册（约 1425 MB），TTS 再进来就是第三个大引擎。
      // 内存不够时宁可不预热：首句播报会晚 1~3 秒，但不会把进程推到 jetsam 线。
      switch (resolveTtsRoute(lang ?? 'zh')) {
        // 系统发音人没有「会话」要建：原生那头是个常驻的 synthesizer。
        case TtsRoute.system:
          return;
        case TtsRoute.zh:
          if (_zh.isLoaded) return;
          if (!KokoroTtsEngine.isPlatformSupported) return;
          if (!await _ttsMemOk(_kKokoroMb)) return;
          if (!await KokoroTtsEngine.isAvailable()) return;
          await _zh.ensureLoaded();
        case TtsRoute.multi:
          if (_st.isLoaded) return;
          if (!await _ttsMemOk(_kSupertonicMb)) return;
          if (!await SupertonicTtsEngine.isAvailable()) return;
          await _st.ensureLoaded();
        case TtsRoute.unsupported:
          return;
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    _markSilent();
    // 作废在飞的那次合成：拿到结果也不会播（原生不再逐帧中断）。
    _gen++;
    // 生成循环也要打断：只停播放器的话，模型会继续跑完这句
    // （Kokoro 长句要几秒、Supertonic 还要走完 8 步），下一句点播报
    // 会直接撞 busy。
    if (_zh.isBusy) _zh.cancel();
    if (_st.isBusy) _st.cancel();
    // 系统发音人走的是另一条通道，不归 audioplayers 管，必须单独停。
    unawaited(SystemTts.stop());
    final p = _playerOrNull;
    if (p == null) return;
    await p.stop();
  }

  /// 把两个引擎的会话还回系统，**保留播放器**（[dispose] 才连播放器一起扔）。
  ///
  /// **为什么必须有人调**：TTS 会话建成后没有任何人释放它（[dispose] 全工程没有
  /// 调用点）。12-09 12:26 的崩溃就是这么来的 —— 12:23 TTS 建在 1938 MB 上，
  /// 12:26 用户回到语音页，ASR 再加 791 MB 直接 2070，SIGKILL。
  /// 按设计 TTS 是语音页里**唯一可以牺牲**的引擎，所以让位的是它，不是 ASR。
  Future<void> releaseSessions({String reason = ''}) async {
    if (!isReady && !isBusy) return;
    final before = await diagFootprintMb();
    _markSilent();
    _gen++; // 作废正在合成的那一句：拿到结果也不会播
    if (_zh.isBusy) _zh.cancel();
    if (_st.isBusy) _st.cancel();

    // 正在合成时**不能直接 close 会话**：`cancel()` 只是置个标记，生成循环要到
    // 下一个分块边界（Kokoro 一档 100~300 ms、Supertonic 一步最长几百 ms）才会
    // 退出，此刻 `OrtSession.run` 很可能还在 native 里跑。这时候 `dispose()` 把
    // 会话关掉就是 use-after-free —— 崩在 .so 里，连 Dart 栈都没有。
    // 所以有界地等它自己退出来；等不到就放弃这次让位（内存紧一点，总比崩了好）。
    if (!await _waitIdle()) {
      await diagLog('tts: 让位放弃（合成还没停）reason=$reason');
      return;
    }

    await _zh.dispose();
    await _st.dispose();
    await diagLog('tts: 已释放会话 reason=$reason 前=${before}MB '
        '后=${await diagFootprintMb()}MB');
  }

  /// 等两台引擎都不在合成。[ms] 是上限 —— 语音页进页不能被这里拖住太久。
  Future<bool> _waitIdle({int ms = 1500}) async {
    final sw = Stopwatch()..start();
    while (isBusy) {
      if (sw.elapsedMilliseconds >= ms) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return true;
  }

  /// 大引擎（ASR / MT）mmap 前调：**放不下就先把自己还回去**。
  ///
  /// 只在不放不行时才动 —— 内存宽裕的机型不该为了一句「可能不够」白丢 3 秒
  /// 重建（Supertonic 建会话实测 2.8 s，Kokoro 2.8 s）。
  ///
  /// [needMb] 传对方引擎的峰值增量：ASR **790**（12-09 12:26:08 `1194 → 1985`）、
  /// MT int8 **880**（12-09 12:22:57 `117 → 1000`）。
  Future<void> releaseIfTight({required int needMb, String reason = ''}) async {
    if (!isReady) return; // 没有会话可还，别白读一次内存
    final fp = await diagFootprintMb();
    if (fp < 0) return;
    final ceiling = _ceilingFor(await _totalRamMb());
    if (fp + needMb <= ceiling) return;
    await releaseSessions(reason: 'yield:$reason');
  }

  Future<void> dispose() async {
    _markSilent();
    await _playerOrNull?.dispose();
    _playerOrNull = null;
    _ctxApplied = false;
    await _zh.dispose();
    await _st.dispose();
  }
}
