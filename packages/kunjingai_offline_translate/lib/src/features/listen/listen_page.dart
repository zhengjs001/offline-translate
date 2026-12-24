import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/audio_route.dart';
import '../../core/device_port.dart';
import '../../core/speak_action.dart';
import '../../core/app_state.dart';
import '../../core/diag.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/mic_foreground.dart';
import '../../core/mic_permission.dart';
import '../../core/rec_config.dart';
import '../../core/screen_awake.dart';
import '../../core/promo_shots.dart';
import '../../core/text_utils.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/asr/asr_filter.dart';
import '../../engine/asr/asr_service.dart';
import '../../engine/asr/onnx_asr_engine.dart';
import '../../engine/asr/vad.dart';
import '../../engine/asr/wav.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_service.dart';
import 'listen_queue.dart';
import 'mic_health.dart';
import 'listen_record_bar.dart';
import 'listen_speak.dart';
import '../shared/missing_lang.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-listen：语种栏 + 气泡列表 + 录音状态机，1:1 还原。
///
/// 二期 W9：录音 → Qwen3-ASR（ORT-Mobile）→ 管线 A 翻译 → 气泡。
/// 音频链路固定 16k / mono / PCM16，模型从已下载的资源包目录懒加载。
class ListenPage extends StatefulWidget {
  const ListenPage({super.key});

  @override
  State<ListenPage> createState() => _ListenPageState();
}

class _ListenPageState extends State<ListenPage> with WidgetsBindingObserver {
  /// idle / recording / paused / processing
  ///
  /// - `recording`：麦克风在采，VAD 切句，计时在走
  /// - `paused`：麦克风停，但**会话没结束** —— 识别队列继续排空，点一下接着录
  /// - `processing`：只在离开页面等队列排空时短暂出现，用户基本看不到
  String _recState = 'idle';

  /// 正在等识别队列排空后才写历史。这期间按钮必须禁用：
  /// 用户此刻再点一下会走 `_startRecording`，而它开头就 `_segments.clear()`，
  /// 会把正等着上屏的最后几句直接清掉。
  bool _saving = false;
  int _seconds = 0;
  Timer? _timer;

  /// 上屏的对话。`id` 是这条气泡的身份 —— 播报状态按它匹配，不按译文文本：
  /// 同一句连着出现两条时，按文本比会让两条同时变成波形、同时被禁点。
  final List<({int id, String src, String mt})> _bubbles = [];

  /// 气泡 id 自增源。不用列表下标：气泡会被裁剪，下标会跟着变。
  int _nextBubbleId = 1;

  /// 流式识别的中间结果。解码是 0.28s/token，一句话 5s+，等全部解完空白太久；
  /// 边解边上屏，第一个字约 1.5s 就能看到。处理完会清掉，正式结果进 [_bubbles]。
  String? _partial;

  /// 边说边识别：录音流 → VAD 切句 → 逐句识别。
  ///
  /// 之前是「录完整个文件再识别」，用户必须点「结束」才看到第一个字。现在录音
  /// 不停，VAD 一判定句尾（停顿 600ms）就把这句丢进队列，识别完直接上屏，
  /// 用户接着说下一句即可。
  ///
  /// 参数为什么这么定（W9「不跟手」的修法）：
  /// - `softCutMs: 4500` 说到 4.5s 后，遇到句中能量低谷（换气 / 词间停顿）就先切；
  /// - `maxSegmentMs: 6000` 一直没有低谷（比如一口气念稿）就 6s 硬切，兜住上限；
  /// - `overlapMs: 200` 切点上留 200ms 重叠，避免半个字两边都听不全，重复的
  ///   文本由 [TextUtils.stripRepeatedPrefix] 在识别后裁掉。
  /// 原来只有 12s 硬切：长句要等到第 12 秒才见到第一个字，再等 5~8s 识别完。
  final VadSegmenter _vad = VadSegmenter(
    // 12-15 实测：把 hangover 提到 1500ms 后短句并成 6~10s 段，模型会提前
    // 结束（24tok 左右就 <asr_text> 收尾），整段只吐开头一两句，CER 反而更差。
    // 恢复细粒度切句；吞吐靠放宽队列 + 排空等待解决，不靠合并音频。
    softCutMs: 4500,
    maxSegmentMs: 6000,
    overlapMs: 200,
    // 400 → 280 → 220。默认值是给「一段完整的话」定的，但听译实际用起来大量是
    // 「你好」「多少钱」「几点」这种两三字的短句。真机日志里被丢的段集中在
    // `弃最长=160~260ms`，正好卡在 280 下面一点 —— 那是一个「对」「好」的长度，
    // 不是噪声。碰麦（<100ms）和咳嗽（~150ms）仍在门槛之下，再往上兜底还有
    // AsrGate 的 filler/empty 文本层。
    minSpeechMs: 220,
  );

  /// 实时 PCM 流；为 null 表示当前走的是「录音到文件」的回退路径。
  StreamSubscription<Uint8List>? _pcmSub;

  /// 流代号。每挂一条新流就 +1，回调里对不上就整条忽略。
  ///
  /// 取消订阅是异步的：旧流可能在 cancel 完成前再吐一条 onDone，而那时新流已经
  /// 挂上了。没有这个守卫，那条迟到的 onDone 会把**好的新流**当死流重建一次。
  int _streamGen = 0;

  /// 当前这条流是什么时候挂上的，用来识别「刚开就结束」的首次激活失败。
  DateTime? _streamOpenedAt;

  /// 连续「刚开就结束」已经免费重开了几次。
  ///
  /// 免费重开（不计入 [MicHealth.maxRebuilds]）本意是兜住 iOS 首次激活音频会话
  /// 失败那一下，但它是**无上限**的：音频会话真的坏了以后，每次 startStream 都
  /// 立刻收到 onDone，于是 stop → 重开 → 立刻结束 → 再 stop……实测 7 秒里刷了
  /// 6 轮，麦克风彻底不可用，界面还显示在录。超过 [maxInstantRestarts] 次就
  /// 不再免费，改走正常重建（会消耗预算、最终退到「已暂停」让用户点继续）。
  int _instantRestarts = 0;
  static const int maxInstantRestarts = 3;

  /// 最后一次收到 PCM 数据的时刻。
  ///
  /// 录音流死掉时**不会报错、也不会结束**（`AudioRecord` 变成 DEAD_OBJECT 后
  /// `record` 插件只是不再推数据），而录音状态和计时器都还在跑 —— 界面看起来
  /// 一切正常，实际麦克风早就哑了。只能靠「多久没数据」这一个信号判断。
  DateTime? _lastPcmAt;

  /// 录音流看门狗：录音中每秒核对一次 [_lastPcmAt]。
  Timer? _watchdog;

  /// VAD 观测窗口：每 10 秒落一行「帧数/峰值/阈值/切句/丢弃」。
  ///
  /// 独立于看门狗，因为两者回答的问题不同：看门狗管「音频还在不在」，
  /// 这一行管「音频在、但有没有达到切句的灵敏度」。用户报「经常识别不出来」时，
  /// 只有这行能区分「麦没开 / 流断了 / 阈值太高」—— 三者界面表现一模一样。
  Timer? _vadStat;

  /// 连续多少个观测窗口「有帧但一点声音都没有」。
  ///
  /// 这是用户完全无感的一类故障：流还在推数据（帧=500）、界面显示在录、
  /// 看门狗也不报（`_lastPcmAt` 一直在更新），可 PCM 全是 0 —— 录到的是
  /// 静音。成因在系统层（输入被别的 App/通话抢走、蓝牙耳机 A2DP 不提供输入、
  /// 麦克风被挡住），代码里只能识别、不能修复，所以至少要说出来。
  int _silentWindows = 0;

  /// 本轮已经提示过「没有收到声音」，避免每 10 秒弹一次。
  bool _warnedNoInput = false;

  /// 本场录音里自动重建过几次流。
  ///
  /// **不是一个只增不减的终身计数**：连续失败才算数，只要中间恢复出正常的
  /// 音频并撑过 [_rebuildForget]，就清零。旧实现只在新会话开始时清零，于是
  /// 一个长会话里零散的几次蓝牙路由抖动会累加成「三次机会用完」，之后任何一次
  /// 抖动都直接判死 —— 用户看到的就是「用着用着突然停了，点继续也不出字」。
  int _micRebuilds = 0;

  /// 上一次重建流的时间，配合 [_micRebuilds] 做衰减。
  DateTime? _lastRebuildAt;

  /// 正在播报译文。
  ///
  /// 播报会让录音流短暂哑掉（音频路由重选），这段静音是**预期内的**，不能
  /// 当成麦克风坏了去重建 —— 判死只会白停一次流、丢掉用户的话，还把额度耗掉。
  bool _ttsBusy = false;

  /// 这一轮播报里已经记过「录音被掐静音」了吗。
  ///
  /// 播报会占住音频路由，输入被掐掉时插件既不报错也不结束流，只是不再推数据。
  /// 看门狗在播报期间不判死（否则每句都白重建一次），但必须把这件事实记下来 ——
  /// 用户说的「边听译文边说话，话丢了」就是它。每条播报只记一次，别刷屏。
  bool _ttsSilentLogged = false;

  /// 播报结束后的「快速判死」窗口（12-14）。
  ///
  /// 12-14 的真机现场（K80 6119）把这个窗口的必要性讲清楚了：
  /// `16:47:27` 播报结束 → `16:47:31.9` 还有音频（上次音频 20ms 前）→ 约
  /// `16:47:33.9` 流断 → `16:47:36.9` 才被看门狗发现，`重建麦 #1 reason=silent`。
  /// 也就是说断流**既不在播报中、也不紧贴播报**，而是播报后几秒内随机发生；
  /// 拖 3 秒才判死的代价，就是用户这几秒里说的话全丢。
  ///
  /// 所以播报一结束就开一个 [fastWindow] 的窗口，窗口内的判死阈值收到
  /// [fastSilenceLimit]（1.5 s）。**只收紧「多久没数据」，不动 3 次重建预算** ——
  /// 窗口内误判一次就白重建一条好流，代价远大于收益。
  DateTime? _fastWatchUntil;

  /// 快速窗口的长度：覆盖「播报结束 + 音频路由切回」那几秒，够发现断流，
  /// 又短到来不及把正常的长解码抖动误判成死流。
  static const Duration fastWindow = Duration(seconds: 5);

  /// 窗口内的判死阈值。取 1.5 s：PCM 是 20~100 ms 一块地推，1.5 s 没一块
  /// 已经远超调度抖动；而看门狗是 1 s 一跳，实际发现延迟落在 1.5~2.5 s。
  static const Duration fastSilenceLimit = Duration(milliseconds: 1500);

  /// 正在重建流 —— 看门狗和「继续」可能同时发现流死了，别重复重建。
  bool _micRebuilding = false;

  /// 「用户希望麦克风在工作」。
  ///
  /// 不能拿 `_recState` 判断：`_startRecording` 里流是先开、状态后设，
  /// 这中间的 onDone/onError 会被误判成「没在录」而放过。暂停、保存、离开页面
  /// 都会把它置 false，自动重建只在这个标志为 true 时才动手。
  bool _micWanted = false;

  /// 上一次页面销毁时是不是正在录音，以及销毁的时刻（进程级，跨实例）。
  ///
  /// 用途只有一个：**页面闪断后把麦接回来**。日志里 17:04:05 离页、
  /// 17:04:06 就回来了，中间 0.6 秒没人来得及操作 —— 这种重建会把正在进行的
  /// 录音静默丢掉，界面只是从「暂停」变回「开始」，用户接着说话却一个字不出。
  /// 用户报的「经常识别不出来」里最像的就是它，所以看一眼时间戳就能自己接管。
  static bool _wasRecording = false;
  static DateTime? _disposedAt;

  /// 判定「闪断」的窗口：真的离开页面不会在 3 秒内又回来。
  static const Duration _resumeWindow = Duration(seconds: 3);

  /// 多久没有 PCM 就判定流已死、一场录音最多自动重建几次。
  ///
  /// 判据本身在 [MicHealth]（纯函数、可单测），这里只放实例。
  static const MicHealth _micHealth = MicHealth();

  /// 看门狗检查间隔。
  static const Duration _watchdogTick = Duration(seconds: 1);

  /// 待识别的句子队列。ASR 会话是单例（同时只能跑一句、且要串行用 KV 缓存），
  /// 所以只能排队，不能并发。
  ///
  /// [continued] 跟着段一起排：它决定识别结果能不能做「切点去重」。软切/硬切
  /// 造出来的段开头叠着上一段 200 ms 音频，才可能出现同一个字识别两遍；自然停顿
  /// 切出来的段没有重叠，两段前缀相同是用户真的重复说话。这个标记从 VAD 一路
  /// 传到文本层，中间不能丢，否则就会重演「你要快速死，给我！」被裁成
  /// 「死，给我！」—— 内容凭空少一半，比留一处重复难看得多。
  final List<({Float32List pcm, bool continued})> _segments = [];
  Future<void>? _worker;
  int _queued = 0;

  /// 背压阈值：最多排 2 句、或排队音频累计 8 秒，再多就丢最旧的。
  ///
  /// 为什么必须有：识别是 0.29s/token 的串行队列，说话却可以一直说。不设上限时
  /// 队列只进不出，延迟一路滚雪球 —— 用户看到的「实时翻译」其实是几十秒前的
  /// 自己，而且永远追不上。宁可跳段，也不让延迟发散。
  // 连续语音兜底：从 2 句/8s 提到 8 句/40s，宁可多排几秒也不要静默丢句
  // （丢句对准确率测试是致命的；真机连续说时 UX 上也宁可稍晚出字）。
  static const ListenQueue _queue = ListenQueue(
    maxQueued: 200,
    maxSeconds: 1200,
  );

  /// 「已跳过一段」的提示只弹一次，否则连续说话会一直弹。
  bool _skipToastShown = false;

  // 录音器延迟创建：进页面就 new 会在没有插件的环境（桌面/测试）抛 MissingPluginException，
  // 而且用户可能只是来看看，没必要提前占麦克风通道。
  AudioRecorder? _recorder;
  AudioRecorder get _rec => _recorder ??= AudioRecorder();

  /// ASR 会话是**进程级共享**的（见 [AsrService]）：面对面页也用同一份，
  /// 各建一个会白占 750MB。
  OnnxAsrEngine get _asr => AsrService.instance.engine;

  /// 翻译引擎**恒为 ML Kit**，不跟用户选择走 —— 本页要同时常驻 ASR
  /// （1.05 GB），再叠 Qwen3 int4 的约 542 MB 会明显推高 jetsam 风险。
  /// 详见 [AppState.voiceTranslatorEngine]。语种也因此恒为 ASR 的 28 种。
  TranslatorEngine? _mtRef;
  TranslatorEngine get _mt =>
      _mtRef ??= AppScope.of(context).voiceTranslatorEngine;
  late final PipelineA _pipeline = PipelineA(_mt);

  /// 本页已经提示过「缺语言包」的语种。
  ///
  /// 同传是**连续流**：缺模型时每一句都失败，不节流的话弹窗会一句接一句
  /// 往上盖，字幕彻底看不见。同一语种一次会话只打扰一次，用户点了「去下载」
  /// 就等它下完（资源页 / 通知栏都有进度）。
  final Set<String> _missingPrompted = <String>{};

  void _promptMissingLang(String code) {
    if (!mounted) return;
    if (!_missingPrompted.add(code)) return;
    unawaited(showMissingLangDialog(context, code));
  }

  /// 自动播报队列（只有一格待播槽位，见 [ListenSpeak]）。
  ///
  /// 同声传译的产品定义是「听到译文」：只把字打在屏幕上，用户还得盯着看，
  /// 一边听一边看就失去了同传的意义。所以**接了耳机就自动念**，让耳机里
  /// 就是翻译后的声音。
  ///
  /// 为什么必须接耳机（和面对面页同一条）：外放出来的译文会被同一台手机的
  /// 麦克风收进去，下一句就变成「自己念给自己听」，识别结果一路自我复读。
  late final ListenSpeak _speaker = ListenSpeak((text, lang, tag) async {
    // **合成不必再手动让路。**
    //
    // 早先这里靠「等识别队列清空（上限 2.5 s）」来避免和 ASR 抢线程，但连续
    // 说话时队列永远不空，于是每次都白等满 2.5 s —— 播报固定晚 2.5 秒，却仍
    // 然挡不住并发（合成跑到一半新句子才切出来）。
    //
    // 现在改成引擎层的一把全局推理闸（`InferGate`）：ASR / MT / TTS 同一时刻
    // 只跑一路，ASR 优先级最高。这里只管提交，排不排队由闸决定。
    final r = await TtsService.instance.speak(text, lang: lang, tag: tag);
    _warnOnce(r, lang);
    // `speak` 在**开始播放**时就返回了，不等念完。这句不等，下一句一提交就会
    // 直接打断当前这句（同一个 AudioPlayer，play 会先 stop），用户听到的是
    // 每句只念半个字。所以这里等到真的念完再让队列取下一句。
    if (r == TtsOutcome.playing) await _waitUntilSilent();
  });

  /// 等到当前这句念完（[TtsService.speaking] 归位）。
  ///
  /// 用监听而不是轮询：播报时长是估出来的（按时长定时器），轮询要么太密要么
  /// 漏拍。40s 只作兜底 —— 真挂住了也不能让队列永远卡死。
  Future<void> _waitUntilSilent() async {
    final n = TtsService.instance.speaking;
    final done = Completer<void>();
    void onChange() {
      if (n.value == null && !done.isCompleted) done.complete();
    }

    n.addListener(onChange);
    try {
      if (n.value != null) {
        await done.future.timeout(
          const Duration(seconds: 40),
          onTimeout: () {},
        );
      }
    } finally {
      n.removeListener(onChange);
    }
  }

  /// 自动播报的失败提示**每个语种只弹一次**。
  ///
  /// 自动播报最大的坑是**静默失败**：资源包没下、目标语种没有可用引擎 ——
  /// 全都表现为「识别翻译都正常，就是没声音」，用户完全
  /// 无从判断该去修什么。手动喇叭按钮会弹 toast，自动路径没人点按钮，就得
  /// 自己说一次；但不能每句都弹（一场会几十句，屏幕会被 toast 糊满）。
  ///
  /// 按语种记账而不是一个总开关：一场会里换过一次语言对（中→英，中→泰），
  /// 用总开关的话泰语没声音这件事永远没人告诉用户 —— 而它恰恰是能修的
  /// （去系统设置装发音人）。
  final Set<String> _speakWarnedLangs = <String>{};

  void _warnOnce(TtsOutcome r, String lang) {
    if (!mounted) return;
    final String? key = switch (r) {
      TtsOutcome.noModel => 'toast.ttsMissing',
      // 包在、只是这台机器同时跑 ASR + MT + TTS 放不下：说「请先下载」等于骗人。
      TtsOutcome.noMemory => 'toast.ttsNoMemory',
      // 本机没装该语种的系统发音人：内存够、包也在，用户去系统设置就能修。
      TtsOutcome.noVoice => 'toast.ttsNoVoice',
      TtsOutcome.unsupported => 'toast.ttsUnsupported',
      TtsOutcome.failed => 'toast.ttsFail',
      _ => null,
    };
    if (key == null) return;
    final primary = lang.contains('-')
        ? lang.split('-').first
        : lang.toLowerCase();
    if (!_speakWarnedLangs.add(primary)) return;
    _toast(context.t(key));
  }

  bool get _asrLoading => AsrService.instance.loading;
  bool get _asrReady => AsrService.instance.ready;

  /// 未就绪的原因，决定底部提示与 toast 文案：
  /// - `missing`：目录里连 encoder 都没有 —— 确实没下载
  /// - `broken`：文件在，但缺件或加载失败 —— 要引导「删除后重新下载」，
  ///   不能笼统说「请先下载」，否则用户看着「占用 767 MB」会一头雾水
  String get _asrIssue => AsrService.instance.issue;
  String? _recPath;

  /// 资源包下载完成后自动重试一次 ASR 加载（见 [_onPacksChanged]）。
  ///
  /// 为什么需要：用户停在听译页时包还没下完，`_load()` 走完就失败、`_issue`
  /// 停在 `broken`，底部一直挂着「资源包不完整」。而下载其实正在后台跑，
  /// 几分钟后 100% 落盘 —— 但**没有任何人再去调一次 `warmUp()`**，界面就
  /// 永久停在那个结论上，看起来像「下了也没用」。
  bool _asrRetryPending = false;
  Timer? _asrRetryTimer;
  AppState? _packsRef;

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮。引用计数在 ScreenAwake 里，页面栈切换时
    // initState / dispose 的先后没有保证，逐页 toggle 会互相关掉。
    unawaited(ScreenAwake.hold());
    // 语音页在场期间 ASR 与 Qwen3 MT 是**共存**的（约 1.83 GB）。告诉 AsrService
    // 别让 Qwen3 加载时把 ASR 踢掉 —— 那是这两页要用的大头，一踢就成乒乓闪退。
    AsrService.enterVoiceUi();
    // 后台/锁屏期间麦克风可能被系统掐掉，回到前台要能自检并重建。
    WidgetsBinding.instance.addObserver(this);
    // 之前只注册了「有没有未保存内容」，保存时落到 AppNav 的桩数据 ——
    // 历史里记的是「你好，很高兴认识你」这种示例，用户真正说过的一句都没存。
    AppNav.registerUnsaved(
      AppRoutes.listen,
      () => _bubbles.isNotEmpty,
      onSave: _saveToHistory,
      // 宿主从 SDK 外面退出时也要停麦 —— 否则退出去以后还在采。
      onLeave: _teardown,
    );
    // 仅生成商店宣传图时（见 promo_shots.dart，release 默认关闭）填充示例对话；
    // 同时跳过 ASR 预热，避免底部出现「语音模型加载中…」这种临时态。
    if (kPromoShots) {
      for (final b in kPromoListenBubbles) {
        _bubbles.add((id: _nextBubbleId++, src: b.src, mt: b.mt));
      }
      AsrService.instance.markReady();
    } else {
      _warmUpAsr();
      // 页面闪断后接管：刚才在录音、而且 3 秒内就回来了（说明不是用户真的
      // 离开），就把麦自己拿回来。**只在「本来就在录」时才动** —— 用户只是
      // 进来看看历史、没开过麦的情况一律不碰，不会突然抢麦克风。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_wasRecording) return;
        final at = _disposedAt;
        _wasRecording = false;
        if (at == null || DateTime.now().difference(at) > _resumeWindow) return;
        unawaited(
          diagLog(
            'listen: 页面闪断后自动恢复录音 '
            '(${DateTime.now().difference(at).inMilliseconds}ms)',
          ),
        );
        unawaited(_startRecording(quiet: true));
      });
    }
    // 播报用的 TTS 等翻译器建完再预热：三个引擎同时建会话会互相抢 CPU（ASR
    // 曾从 6.6 s 拖到 16.8 s），而 TTS 又是最占内存的一个（Kokoro 实测 +646 MB）。
    // 按**目标语种**预热 —— 中译英就把 Supertonic 建起来，别再把中文那台也点着。
    // 内存不够时 `warmUp` 自己会跳过，首句播报晚 1~3 秒而已。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        _warmUpTranslate().then((_) async {
          if (!mounted) return;
          await TtsService.instance.warmUp(
            lang: AppScope.of(context).langPair(AppRoutes.listen).$2,
          );
        }),
      );
    });
    // 共享的 ASR 实例可能在别的页面被预热/加载失败，状态变了这里要重绘
    // （底部提示行、按钮可用性都依赖它）。
    AsrService.instance.addListener(_onAsrChanged);
    // 播报开始/结束都要知道：播报期间不判录音死活，播报一结束立刻自检。
    TtsService.instance.speaking.addListener(_onTtsSpeaking);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = AppScope.of(context);
    if (identical(s, _packsRef)) return;
    _packsRef?.removeListener(_onPacksChanged);
    _packsRef = s..addListener(_onPacksChanged);
  }

  /// 包状态一变就看看是不是「ASR 刚下完但还没加载」。
  ///
  /// 只在 `done` 且引擎没就绪时补一次。
  ///
  /// 不会死循环靠两道闸：① `_asrRetryPending` 一旦置位本次页面生命周期内不再
  /// 自动重试；② 加载失败只会写 `issue='failed'`，**不再** `invalidatePackage`
  /// 把包退回 idle —— 退回会触发整包重下，而重下完照样建不起来（包本来是好的）。
  void _onPacksChanged() {
    if (!mounted || _asrRetryPending) return;
    final svc = AsrService.instance;
    if (svc.ready || svc.loading) return;
    if (_packsRef?.status('asr') != PkgStatus.done) return;
    _asrRetryPending = true;
    // 留一秒收尾窗口：下载器把最后一个文件 rename 到位、或 iOS 后台会话
    // 回报 done 与 Dart 侧可见之间还有一点延迟，立刻 stat 可能正好扑空。
    // **存句柄在 dispose 里取消** —— 裸 `Future.delayed` 会让 widget 测试报
    // 「A Timer is still pending even after the widget tree was disposed」。
    _asrRetryTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) unawaited(_warmUpAsr());
    });
  }

  /// 播报状态翻转。
  ///
  /// 播报会把 `AudioRecord` 掐哑（音频路由重选 / 焦点变化），而插件不报错、
  /// 只是不再推数据 —— 等看门狗 3 秒后发现，用户已经白丢一句话的开头。
  /// 所以播报一结束就主动探一次，比被动等看门狗快 2~3 秒。
  void _onTtsSpeaking() {
    final busy = TtsService.instance.speaking.value != null;
    if (busy == _ttsBusy) return;
    _ttsBusy = busy;
    if (busy) {
      _ttsSilentLogged = false;
      return;
    }
    // 播报期间**不再**每跳刷新 [_lastPcmAt]（那会掩盖输入到底有没有被掐掉），
    // 结束时重新起算：真哑了交给下面这次探测去发现，它比看门狗快 2~3 秒。
    _lastPcmAt = DateTime.now();
    // 同时开一段快速判死窗口：真机断流多发生在播报后几秒（见 [_fastWatchUntil]），
    // 那时还按 3 秒判死，用户已经白丢一句话的开头。
    _fastWatchUntil = DateTime.now().add(fastWindow);
    if (!_micWanted || _recState != 'recording' || _micRebuilding) return;
    unawaited(_healAfterTts());
  }

  Future<void> _healAfterTts() async {
    if (await _probeAudio(const Duration(milliseconds: 500))) return;
    if (!mounted || !_micWanted || _recState != 'recording') return;
    debugPrint('[listen] 播报结束后没有音频，重建录音流');
    await _recoverMic('after-tts');
  }

  void _onAsrChanged() {
    if (mounted) setState(() {});
  }

  /// 回到前台时自检一次录音流。
  ///
  /// 锁屏 / 切到别的应用这一段时间是最容易掉麦的场景：带 microphone 类型的
  /// 前台服务能保住进程不被冻结，但 `AudioRecord` 仍可能因为路由变化或系统
  /// 策略变成 DEAD_OBJECT。而它的症状是「不报错、只是不再推数据」，等用户
  /// 切回来时看门狗可能已经把三次预算用完、停在「已暂停」了。
  /// 所以一回到前台就主动探一次，别等用户发现不出字。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!_micWanted || _recState != 'recording') return;
    unawaited(_healOnForeground());
  }

  Future<void> _healOnForeground() async {
    if (_micRebuilding) return;
    // 前台服务也可能被系统回收过（Android 12+ 后台启动限制），顺手补一次。
    unawaited(MicForeground.update('正在同声传译'));
    if (await _probeAudio(const Duration(milliseconds: 600))) return;
    if (!mounted || !_micWanted || _recState != 'recording') return;
    debugPrint('[listen] 回到前台没有音频，主动重建录音流');
    await _recoverMic('foreground');
  }

  /// 已存过就不再重复写一条。
  bool _saved = false;

  /// 存真实气泡到历史：一句一行，记录详情按同传听译的气泡样式还原。
  Future<void> _saveToHistory() async {
    if (_saved) return;
    _saved = true;
    // 立刻置灰按钮：排空队列可能要好几秒，这期间不能再开新录音。
    if (mounted) setState(() => _saving = true);

    // 文件回退模式没有 VAD，整段识别只在 stop 拿到完整文件时才做得了。
    // 这是离开前最后的机会，不做这一下整场录音一条都存不进去。
    if (_fileMode) await _recognizeFileFallback();

    // 队列里可能还有没识别完的句子 —— 暂停时刚 flush 出来的半句、或者用户
    // 说完立刻点返回时还在解码的那句。不等它们上屏就写历史，最后 1~2 句会
    // 静默丢掉。识别一句要 1~3 秒，所以要给个提示，否则像卡死。
    if (_segments.isNotEmpty && mounted) {
      _toast(context.t('listen.recognizingN', {'n': '${_segments.length}'}));
    }
    await _pump();
    if (!mounted || _bubbles.isEmpty) return;

    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.listen);
    final zh = AppStrings.of(context).isZh;
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hhmm = '${two(now.hour)}:${two(now.minute)}';
    state.addHistory(
      HistoryEntry(
        type: '同传听译',
        summary:
            '同传听译 · ${Languages.label(pair.$1, zh: zh)}→${Languages.label(pair.$2, zh: zh)}',
        meta: '${_bubbles.length} 句 · $hhmm',
        src: _bubbles.first.src,
        mt: _bubbles.first.mt,
        key: 'listen-${now.millisecondsSinceEpoch}',
        srcLang: pair.$1,
        tgtLang: pair.$2,
        lines: [for (final b in _bubbles) HistoryLine(src: b.src, mt: b.mt)],
        createdAt: now.millisecondsSinceEpoch,
      ),
    );
  }

  /// 气泡列表的滚动控制器：保证「最新的一句」始终在屏幕上。
  final ScrollController _scroll = ScrollController();

  /// 有新内容就滚到底。
  ///
  /// [force] 用于「来了一条新记录」—— 这条必须可见；流式出字时不 force，
  /// 只跟随原本就贴着底部的情况，避免用户往上翻看历史时被强行拽回来。
  void _followEnd({bool force = false}) {
    // 必须在下一帧布局**之前**取值：布局后 maxScrollExtent 已经变大，
    // 但 pixels 还没动，那时判断「是否贴底」永远是 false。
    final stick = force || _isNearBottom();
    if (!stick) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if ((target - _scroll.position.pixels).abs() < 4) return;
      unawaited(
        _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  bool _isNearBottom() {
    if (!_scroll.hasClients) return true; // 还没建出来（空态）：当然要贴底
    final p = _scroll.position;
    return p.maxScrollExtent - p.pixels <= 80;
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对，还回常亮名额。
    unawaited(ScreenAwake.release());
    // 记下「销毁时是不是在录」，供闪断后的自动接管判断（见 [_wasRecording]）。
    // 必须在下面把 _recState 改掉之前取。
    _wasRecording = _recState == 'recording';
    _disposedAt = DateTime.now();
    // 与 initState 的 enterVoiceUi 成对。最后一个语音页走掉时，由 AppState 决定
    // 要不要把 ASR 的 1.05 GB 收回去（只有装载了 Qwen3 才需要）。
    AsrService.exitVoiceUi();
    WidgetsBinding.instance.removeObserver(this);
    AppNav.unregisterUnsaved(AppRoutes.listen);
    AsrService.instance.removeListener(_onAsrChanged);
    _packsRef?.removeListener(_onPacksChanged);
    _packsRef = null;
    _asrRetryTimer?.cancel();
    TtsService.instance.speaking.removeListener(_onTtsSpeaking);
    _timer?.cancel();
    // 先撤意图再停看门狗：页面销毁时 cancel 流会触发 onDone，
    // 那时再去重建麦克风就纯属浪费了。
    _micWanted = false;
    _stopWatchdog();
    _pcmSub?.cancel();
    _vad.onSegment = null;
    // 页面没了就没人消费队列了，留着只会让 worker 往死掉的 State 里 setState。
    _segments.clear();
    // 离开页面就别再念了：待播的清掉，正在念的也停掉（不然人已经回到首页，
    // 耳机里还在念上一句）。
    _speaker.clear();
    unawaited(TtsService.instance.stop());
    _scroll.dispose();
    // 收掉前台服务与通知：不 stop 会留下一条永远「正在同声传译」的假通知，
    // 还会白持一把唤醒锁。
    unawaited(MicForeground.stop());
    _recorder?.dispose();
    // 不能 dispose 引擎：它是进程级共享的（面对面页也在用），
    // 在这里关掉会让另一个页面下次识别直接抛。
    super.dispose();
  }

  /// 懒加载 ASR：750MB 的会话建起来要几秒，进页面就开始，别等按了麦克风才转圈。
  ///
  /// 真正的加载在 [AsrService] 里做（面对面页共用同一份），这里只负责在加载
  /// 结束后把「包不完整」这个结论回灌给资源页。
  Future<void> _warmUpAsr() async {
    final svc = AsrService.instance;
    // 并发调用共享同一个 Future，重复调用无副作用（面对面页可能同时在预热）。
    await svc.warmUp();
    // 成功就解锁，允许下次「包又被删了再下」时继续自动补加载；
    // 失败保持锁定 —— 否则每次 notify 都会再撞一次，白烧几秒 CPU 和一次 OOM 风险。
    if (svc.ready) _asrRetryPending = false;
    if (!mounted) return;
    // 只有「文件缺失 / 不完整」才把包退回可下载态：加载异常（图与权重不匹配、
    // OOM）不代表包坏了，不能把 961MB 的包退回去逼用户重下。
    if (svc.broken) AppScope.of(context).invalidatePackage('asr');
    setState(() {});
  }

  /// 翻译器同样是「首次调用才创建」：MLKit 的 `OnDeviceTranslator` 构造 + 模型
  /// 加载要 1~3 秒，这段全压在第一句的译文上，会把「首句慢」叠得更明显。
  ///
  /// **只在语言包已下载时预热**：否则等于替用户偷偷触发 30MB 下载，还可能撞上
  /// 资源页自己的下载流程。
  Future<void> _warmUpTranslate() async {
    final pair = AppScope.of(context).langPair(AppRoutes.listen);
    try {
      if (!await _mt.isModelDownloaded(pair.$2)) return;
      // 内容无所谓，目的是让引擎把 translator 建起来；结果直接丢弃。
      await _pipeline.translateText(
        '你好',
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
    } catch (_) {
      // 预热失败不影响功能：真到翻译时还会再试一次。
    }
  }

  /// 模型目录 / 完整度判断已挪进 [AsrService]（面对面页共用同一份会话）。
  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.listen);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
      // 语音场景只给 28 种（24 全语音 + 4 仅文字），跟听译的实际能力对齐。
      languages: Languages.voiceAvailable(),
      textOnlyCodes: Languages.voiceTextOnly,
    );
    if (picked != null && mounted) {
      state.setLang(
        AppRoutes.listen,
        src: isSrc ? picked.code : null,
        tgt: isSrc ? null : picked.code,
      );
    }
  }

  String _langName(String code) {
    // 查的是「两个引擎的并集」：Qwen3 独有的粤语、柬埔寨语也要能显示名字。
    final l = Languages.byCode(code);
    if (l == null) return context.t('picker.unknown');
    // 随界面语言切换：中文界面 en 显示「英语」，英文界面才显示 English。
    return AppStrings.of(context).isZh ? l.zh : l.en;
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _recState == 'recording') setState(() => _seconds++);
    });
  }

  void _toggleRecording() {
    if (_recState == 'recording') {
      unawaited(_pauseRecording());
      return;
    }
    if (_recState == 'paused') {
      unawaited(_resumeRecording());
      return;
    }
    if (_saving) return; // 保存中：队列里的句子不能在这时被清掉
    unawaited(_startRecording());
  }

  /// 是否走的是「录到文件、结束时整段识别」的回退路径（少数机型不支持流式）。
  ///
  /// 这类路径没有 VAD，暂停时不能 flush 半句，尾巴要等 `_rec.stop()` 拿到
  /// 完整文件才能识别。
  bool get _fileMode => _pcmSub == null && _recPath != null;

  /// [quiet] 用于「页面闪断后自动接管」：这条路径不该弹任何提示 ——
  /// 用户没点任何按钮，屏幕上突然冒出「请先下载语言包」只会莫名其妙。
  /// 拦不住就静默退回「未在录」，等用户真的点麦时再走完整流程。
  Future<void> _startRecording({bool quiet = false}) async {
    if (!_asrReady) {
      // 开麦被拦是「说了话没反应」的第一大类成因，必须能事后对账 ——
      // 用户只会说「点了麦不说话」，日志里得有这一行才能排除它。
      unawaited(
        diagLog(
          'listen: 开麦被拦 ASR 未就绪 '
          'issue=${AsrService.instance.issue} loading=${AsrService.instance.loading}',
        ),
      );
      if (!quiet) _toast(context.t(_asrHintKey));
      if (!_asrLoading) _warmUpAsr();
      return;
    }
    // 缺翻译语言包就别开麦：等用户说完一整句、译文翻不出来才弹窗，那一句
    // 白说了（气泡里留个「—」，用户还得重说）。拍照 / 文字页在点「翻译」时
    // 就拦，这里对齐成「点麦就拦」。返回 false 时弹窗已经弹过，用户去下载
    // 期间不开麦 —— 录了也是白录。
    //
    // 自动接管跳过这一步：刚才就在录，说明包一定齐；再弹一次只会打断用户。
    if (!quiet) {
      final precheckPair = AppScope.of(context).langPair(AppRoutes.listen);
      if (!await ensureLangPacksReady(
        context,
        src: precheckPair.$1,
        tgt: precheckPair.$2,
        engine: _mt,
      )) {
        return;
      }
    }
    if (!mounted) return;
    try {
      if (!await _rec.hasPermission()) {
        unawaited(diagLog('listen: 开麦被拦 无麦克风权限'));
        if (!quiet && mounted) _toast(context.t('listen.micDenied'));
        return;
      }
      // 运行时权限 granted ≠ 系统真让录：AppOps 被设成 ignore 时 AudioRecord
      // 会被 AudioPolicy 直接拒绝。提前拦下并明确提示「没有麦克风权限」，
      // 不再等开麦失败后弹含义模糊的「录音或识别失败」。
      if (!await MicPermission.osAllowed()) {
        unawaited(diagLog('listen: 开麦被拦 系统录音权限被禁(AppOps)'));
        if (!quiet && mounted) _toast(context.t('listen.micDenied'));
        return;
      }
      _segments.clear();
      _queued = 0;
      _vad.reset();
      _vad.onSegment = _enqueueSegment;
      // 新会话：允许重新自动救流（上一场用掉的重建次数不算到这一场）。
      _micWanted = true;
      _micRebuilds = 0;
      _lastRebuildAt = null;
      _instantRestarts = 0;
      _silentWindows = 0;
      _warnedNoInput = false;
      // 新会话：上一场的最后一句不能成为这一场的先验（可能隔了几小时、
      // 甚至换了语种方向）。上下文接力只在本场录音内有效。
      _asr.resetContext();
      // 优先走实时 PCM 流：VAD 要跟得上说话，只有流能拿到「边录边到」的样本。
      //
      // 失败要重试一次再降级。iOS 上 startStream 抛错的头号原因是上一路录音
      // 还没释放干净（用户反复点麦、页面刚重建），此时 stop 一次再开就好；
      // 直接降级成「录到文件」是最糟的结果 —— 文件模式没有 VAD，界面照样显示
      // 在录，却要等用户点暂停才整段识别，用户看到的就是「怎么一个字都不出」。
      Stream<Uint8List>? stream;
      Object? firstErr;
      for (var attempt = 0; attempt < 2 && stream == null; attempt++) {
        try {
          stream = await _rec.startStream(kSpeechRecordConfig);
        } catch (e) {
          firstErr = e;
          unawaited(diagLog('listen: 流式开麦失败 #${attempt + 1} $e'));
          try {
            await _rec.stop();
          } catch (_) {}
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
      if (stream != null) {
        _attachStream(stream);
        // 上一次可能走过文件回退，路径不清会让 [_fileMode] 误判。
        _recPath = null;
      } else {
        // 少数机型 / 定制 ROM 不提供流式录音：退回「录到文件、结束时整段识别」。
        // 体验降级但不至于完全不能用；必须留痕，否则「只有整段才出字」会被当成 bug。
        unawaited(diagLog('listen: 降级为文件模式（流式两次都失败）$firstErr'));
        _pcmSub = null;
        final tmp = await getTemporaryDirectory();
        final path =
            '${tmp.path}/listen_${DateTime.now().millisecondsSinceEpoch}.wav';
        await _rec.start(kSpeechFileRecordConfig, path: path);
        _recPath = path;
        // 必须让用户知道：这条路径没有 VAD，界面照样显示「在录」，但要等他点
        // 暂停才整段识别。不提示的话这就是纯的「怎么一个字都不出」。
        if (mounted) _toast(context.t('toast.fileMode'));
      }
      if (!mounted) return;
      setState(() {
        _recState = 'recording';
        _seconds = 0;
      });
      _startTimer();
      _startWatchdog();
      // 必须在**还在前台**的这一刻拉起 microphone 类型的前台服务：
      // Android 14 起，应用不可见时启动这类服务会被系统直接拒绝。
      // 晚一步就只能录到前台这一段，切后台立刻哑掉。
      unawaited(MicForeground.start(text: '正在同声传译'));
      unawaited(diagLog('listen: 开麦 模式=${_fileMode ? 'file' : 'pcm'}'));
    } catch (e) {
      _micWanted = false;
      unawaited(diagLog('listen: 开麦失败 $e'));
      // 权限在检查与开麦之间被收回（或 AppOps 被禁）时同样是权限问题，
      // 不能一律说成「录音或识别失败」。
      final hintKey = await MicPermission.failureKey();
      if (!quiet && mounted) _toast(context.t(hintKey));
    }
  }

  /// VAD 收出一句：入队，交给串行 worker 识别。
  void _enqueueSegment(Float32List seg, bool continued) {
    // 12-15 A01：一句「…咖啡厅碰面。」被现场声学切成 2.7s + 0.5s，0.5s 尾段
    // 太短，"碰面" 被听成 "正面"。只要尾段是软切续段（开头叠着上一段）且
    // 不足 1.2 秒（12-16 从 1s 放宽）、上一段还在队列里 -> 拼回上一段。
    final ms = seg.length * 1000 ~/ 16000;
    if (continued && ms < 1200 && _segments.isNotEmpty) {
      final prev = _segments.last;
      final merged = Float32List(prev.pcm.length + seg.length);
      merged.setRange(0, prev.pcm.length, prev.pcm);
      merged.setRange(prev.pcm.length, merged.length, seg);
      _segments.last = (pcm: merged, continued: prev.continued);
      unawaited(
        diagLog(
          'listen: 并短尾 ${(seg.length / 16000).toStringAsFixed(1)}s '
          '→ 上一段 ${(merged.length / 16000).toStringAsFixed(1)}s',
        ),
      );
      _queued = _segments.length;
      if (mounted) setState(() {});
      _pump();
      return;
    }
    _segments.add((pcm: seg, continued: continued));
    _dropBacklog();
    _queued = _segments.length;
    if (mounted) setState(() {});
    // 这行是时间线的起点。用户反馈「播报念完才出字」有两类成因 —— 麦克风在
    // 播报期间哑掉（切句本身就晚了）、或者译文把上屏堵住（切句正常、出字晚）。
    // 日志自带时间戳，对着 `tts:` / `listen: 出字` 一比就能分辨，不用再猜。
    // `叠=` 是去重放行标记，出字被裁时靠它分辨「切点重叠」还是「误裁」。
    unawaited(
      diagLog(
        'listen: 切句 ${(seg.length / 16000).toStringAsFixed(1)}s '
        '排=$_queued 叠=${continued ? 1 : 0}',
      ),
    );
    _pump();
  }

  /// 队列过多就丢最旧的未识别段（只保留最新的一两句）。
  ///
  /// 丢的是「还没开始识别」的，正在识别的那一句不受影响 —— 打断它等于白烧一遍
  /// CPU，结果还会丢。
  void _dropBacklog() {
    final drop = _queue.dropCount([for (final s in _segments) s.pcm.length]);
    if (drop == 0) return;
    // 1h 长测发现背压丢句是静默的：日志只有 切句 没有 出字，看起来像 ASR
    // 漏识别。必须落日志，才能和真正的解码失败区分开。
    unawaited(diagLog('listen: 跳段 $drop 排=${_segments.length - drop}'));
    _segments.removeRange(0, drop);
    if (!_skipToastShown && mounted) {
      _skipToastShown = true;
      _toast(context.t('listen.skipped'));
    }
  }

  /// 串行消费队列。Dart 单线程，`_worker` 的赋值/清空之间没有 await，
  /// 所以「刚出队最后一句、新句子同时进来」这种竞态不会漏句。
  Future<void> _pump() async {
    while (true) {
      final running = _worker;
      if (running != null) {
        await running;
        continue; // 等旧的收尾后再看队列里有没有新句子
      }
      if (_segments.isEmpty) return;
      final f = _workerLoop().whenComplete(() => _worker = null);
      _worker = f;
      await f;
    }
  }

  Future<void> _workerLoop() async {
    while (_segments.isNotEmpty) {
      // 等一小会儿再出队：软切产生的短尾段（<1s）会在这段时间里被
      // `_enqueueSegment` 拼回当前段，避免 0.5s 尾词被 ASR 听成近音字。
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (_segments.isEmpty) break;
      final seg = _segments.removeAt(0);
      if (mounted) {
        setState(() {
          _queued = _segments.length;
          _partial = '';
        });
      }
      await _recognizeOne(seg.pcm, overlapped: seg.continued);
      if (mounted) setState(() => _queued = _segments.length);
    }
    if (mounted) setState(() => _partial = null);
  }

  /// 识别一句，失败重试一次。
  ///
  /// ASR 会话是进程级单例，`busy` / `not loaded` 这类瞬时错误重试一次就能过；
  /// 以前直接丢弃，表现就是「说了一句，什么都没发生」，而且不留任何痕迹。
  Future<AsrResult> _transcribeWithRetry(
    Float32List pcm, {
    String? srcLang,
    void Function(String text, int tokens)? onPartial,
  }) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _asr.transcribe(
          pcm,
          srcLang: srcLang,
          onPartial: onPartial,
        );
      } catch (e) {
        if (attempt >= 2) rethrow;
        debugPrint('[listen] asr 第 $attempt 次失败，重试：$e');
        // 给引擎一拍时间收尾（上一个 finally 正在释放 KV）。
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  }

  /// 识别一句 → 翻译 → 上屏。任何一步失败都只影响这一句，不打断后面的队列。
  ///
  /// [overlapped] 来自 VAD：这一段开头叠着上一段的音频尾巴（软切/硬切造成）。
  /// 只有它为真时才允许做切点去重 —— 自然停顿切出来的两段不存在音频重叠，
  /// 文本前缀相同只可能是用户真的重复说了同一句。
  Future<void> _recognizeOne(Float32List pcm, {bool overlapped = false}) async {
    // 源语必须在识别**之前**拿到：它要传给 ASR 强制出字（说了泰语也按英语解），
    // 翻译那一层同样用它，两处用同一份 pair，避免中途改语言时两边不一致。
    final pair = AppScope.of(context).langPair(AppRoutes.listen);
    // **解码前先过音频层。**
    //
    // 音频层只看 pcm，不需要文本，所以能提前判。这一步是纯赚：
    // 1. 判死的段不再白跑 2~3 s 的 encoder + decoder，也不再占 [InferGate]
    //    让后面的真句子排队；
    // 2. 更要紧的是**不会再有「字出来又消失」** —— 以前解码时会流式把字打到
    //    屏幕上，识别结束才判非语音、整条撤回，用户看到的就是「识别出来，
    //    然后又消失」。
    final audioWhy = AsrGate.instance.rejectAudio(pcm);
    if (audioWhy != null) {
      unawaited(
        diagLog(
          'listen: 丢 解码前 '
          '${(pcm.length / 16000).toStringAsFixed(1)}s $audioWhy',
        ),
      );
      return;
    }
    final t0 = DateTime.now();
    String src;
    var tokens = 0;
    var asrMs = 0;
    var bodyIds = const <int>[];
    try {
      final r = await _transcribeWithRetry(
        pcm,
        srcLang: pair.$1,
        onPartial: (text, _) {
          // 每 0.28s 一次，只改一行文本，重绘代价可忽略。
          if (!mounted) return;
          setState(() => _partial = text);
          // 不 force：正在往上翻看历史时，别被流式出字一次次拽回底部。
          _followEnd();
        },
      );
      src = r.text;
      tokens = r.tokens;
      asrMs = r.elapsed.inMilliseconds;
      bodyIds = r.bodyIds;
    } catch (e) {
      // 以前这里是空 catch，一句话凭空消失、连日志都没有。留痕才能区分
      // 「模型没听清」和「引擎真的报错了」。
      unawaited(diagLog('listen: 丢 异常 ${e.runtimeType}: $e', sync: true));
      debugPrint('[listen] asr failed: $e');
      return;
    }
    // **每一段都留一行，不管后面是否被丢弃。** 连续说话时最伤人的是「说了
    // 半天没字、日志里也一片空白」—— 缺口正是靠这行补上的：段长、token 数、
    // 解码耗时三个数一对，就能分清是「模型没出字」还是「我们把它丢了」。
    unawaited(
      diagLog(
        'listen: 识别 ${asrMs}ms '
        '${(pcm.length / 16000).toStringAsFixed(1)}s ${tokens}tok '
        '"${src.length > 24 ? '${src.substring(0, 24)}…' : src}"',
      ),
    );
    if (!mounted) return;
    if (src.isEmpty) {
      unawaited(
        diagLog(
          'listen: 丢 空文本 '
          '${(pcm.length / 16000).toStringAsFixed(1)}s ${tokens}tok',
        ),
      );
      return;
    }
    // 软切/硬切点上有 200ms 重叠音频，切点那个字会被识别两遍（上一句结尾 +
    // 本句开头）。按「上一句后缀 == 本句前缀」裁掉重复的那一半；
    // 整句都是重复的（切点恰好落在同一处）就丢掉，别再上屏一条同样的。
    //
    // **只在 VAD 说「这段叠了上一段」时才裁。** 判据换成音频事实而不是文本巧合：
    // 12-09 19:30:25 实测，用户连着说「你要快速。」「你要快速死，给我！」，
    // 第二句被当重叠裁成「死，给我！」—— 上屏少了 6 个字，只因前一句结尾碰巧
    // 相同。自然停顿切出来的段没有重叠，这种情况一律不裁。
    // 重叠上限也只给 3 字：200 ms 音频正常也就 1~2 个字，8 字的重叠不可能存在。
    final prev = _bubbles.isEmpty ? '' : _bubbles.last.src;
    final trimmed = overlapped
        ? TextUtils.stripRepeatedPrefix(prev, src, maxLen: 3)
        : src;
    if (trimmed.isEmpty) {
      unawaited(
        diagLog(
          'listen: 丢 全重复 '
          '"${src.length > 24 ? '${src.substring(0, 24)}…' : src}"',
        ),
      );
      return;
    }
    src = trimmed;
    // VAD 只判能量，而生成式 ASR 对「有声但没字」的段也必吐一串字
    // （「嗯」「系统」这类高频词）。段特征 + 文本两层兜住，别让幻觉进翻译和播报。
    final why = AsrGate.instance.reject(pcm, src);
    if (why != null) {
      unawaited(diagLog('listen: 丢 非语音 $why ← "$src"'));
      debugPrint('[listen] 丢弃非语音段 $why ← "$src"');
      return;
    }
    // 12-16：删掉了原来的文本级复读去重（AsrEchoGuard）——用户真的把同一句说
    // 两遍时，第二遍会被当复读整句吞掉。真重复 vs 模型复读上下文现在由引擎按
    // 「不带上下文再解一次」区分（onnx_asr_engine._transcribeCore）。
    // **过了闸门才进上下文**（12-14）。噪声幻觉吐出来的「嗯」「Thanks for
    // watching」一旦成为下一句的先验，下一句只会更像幻觉 —— 引擎层看不到
    // 闸门的结论，所以由这里在「这句真的要上屏了」之后才写。
    _asr.setContext(bodyIds);
    // **识别一到就上屏，不等翻译。**
    //
    // 原来这里是「ASR → 翻译 → 一起上屏」，而语音页里 Qwen3 MT 和 ASR 是串行
    // 的两段重活（各 1~3 s）：用户在耳机里听着上一句译文时，这一句其实早就
    // 听出来了、字却还在等翻译，看到的就是「播报完了才出字」。现在先落一条只有
    // 原文的气泡（译文位留空，和流式中间态同一套占位样式），译文回来再按 [id]
    // 原地补进同一条 —— 用户先看到字，再看到译文。
    final id = _nextBubbleId++;
    setState(() {
      _bubbles.add((id: id, src: src, mt: ''));
      _partial = null;
    });
    // 新记录必须露出来：即使用户正在往上翻，这一句也要给到眼前。
    _followEnd(force: true);
    unawaited(
      diagLog(
        'listen: 出字 ${DateTime.now().difference(t0).inMilliseconds}ms '
        '"${src.length > 40 ? '${src.substring(0, 40)}…' : src}"',
      ),
    );
    // 1h 长测准确性判分必须拿到完整文本：上面那行为了人眼扫日志只留 40 字，
    // 自动化测试若拿它算 CER 会把「日志截断」误判成「ASR 丢字」。
    unawaited(diagLog('listen: 全文 "$src"'));

    var mt = '';
    final t1 = DateTime.now();
    try {
      final t = await _pipeline.translateText(
        src,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      // 缺语种模型：原来这里只是把译文留空（气泡显示「—」），用户完全不知道
      // 为什么没翻。现在弹窗点名缺的语言，并给「去下载」直接下它。
      if (t.failure == TranslateFailure.modelMissing) {
        _promptMissingLang(t.missingLang ?? pair.$2);
      }
      mt = t.translation ?? '';
      // 译文空 = 气泡只会显示「—」，和「没翻译」在界面上完全一样。落一行带上
      // 失败码，免得下次又只能靠猜（引擎侧另有 mt: 行记录具体原因）。
      if (mt.isEmpty) {
        await diagLog('listen: 译文空 failure=${t.failure} ${pair.$1}→${pair.$2}');
      }
    } catch (e) {
      // 无 GMS / 引擎异常：保留原文，译文留空由气泡占位。
      await diagLog('listen: 翻译异常 ${e.runtimeType}: $e', sync: true);
    }
    if (!mounted) return;
    final text = mt.isEmpty ? '—' : mt;
    setState(() {
      final i = _bubbles.indexWhere((b) => b.id == id);
      // 找不到（被裁掉 / 已清空）就补一条，绝不让这句凭空消失。
      if (i >= 0) {
        _bubbles[i] = (id: id, src: src, mt: text);
      } else {
        _bubbles.add((id: id, src: src, mt: text));
      }
    });
    unawaited(
      diagLog(
        'listen: 译文 ${DateTime.now().difference(t1).inMilliseconds}ms '
        '总 ${DateTime.now().difference(t0).inMilliseconds}ms',
      ),
    );
    _autoSpeak(text, pair.$2, id);
  }

  /// 接了耳机就把这句译文念出来；没接只上屏。
  ///
  /// 播报不阻塞识别队列：`speak` 内部是「合成完再播」，一句 2~4s，如果在这里
  /// await 它，下一句的识别就得排队等 —— 屏幕上的字幕会跟着卡。所以只投进
  /// [ListenSpeak] 的槽位，由它自己串行念。
  ///
  /// [tag] 是这条气泡的 id，一路传到 `TtsService.speak`：自动播报也要点亮
  /// 「正在念的那一条」，同文本的邻条不能跟着一起亮。
  void _autoSpeak(String text, String lang, Object tag) {
    if (!mounted) return;
    if (text.isEmpty || text == '—') return;
    // 仅文字语种跳过自动播报：字幕已经出来了，不必白等合成再静默失败。
    if (!canSpeakLang(lang)) return;
    unawaited(_speakIfHeadphones(AppScope.of(context).device, text, lang, tag));
  }

  /// 这一页麦克风常开、边录边播，外放会被同一台手机的麦克风录进下一句，
  /// 所以只在「确认接了耳机」时才自动念（[AudioRoute.hasHeadphones]）：
  ///
  /// * 宿主接了 [DevicePort] → 按宿主的 `hasExternalAudio()`（蓝牙 / 有线 / USB 都算）；
  /// * 宿主没接端口（SDK 空壳 demo）→ 走 SDK 自带原生 `audioOut` 探测系统输出路由；
  /// * 探测不可用 / 没接耳机 → **不念**，只上屏。
  ///
  /// 之前这里是「没注入端口就照念」的 fail-open，导致 SDK 没接耳机也会外放；
  /// 现在改为缺省静音，宁可用户手动点喇叭也不自动外放。
  Future<void> _speakIfHeadphones(
    DevicePort? device,
    String text,
    String lang,
    Object tag,
  ) async {
    if (!await AudioRoute.hasHeadphones(device: device)) return;
    if (!mounted) return;
    _speaker.submit(text, lang, tag);
  }

  /// 暂停：只停麦克风，**不结束会话**。
  ///
  /// 识别队列照跑不误 —— 麦克风和识别是两件互不阻塞的事，暂停时已经切出来的
  /// 句子还得继续出字。
  Future<void> _pauseRecording() async {
    if (_recState != 'recording') return;
    _timer?.cancel();
    // 先关意图，再停麦克风：否则 stop/pause 触发的 onDone 会把这次正常的
    // 停止当成「流意外中断」，转头又去重建一条流。
    _micWanted = false;
    _stopWatchdog();
    setState(() => _recState = 'paused');
    // 停麦必须留痕：用户回来接着说话却没反应时，先要能分清「麦是停着的」
    // 还是「麦开着但没切句」。
    unawaited(diagLog('listen: 停麦 已录=${_seconds}s 队列=${_segments.length}'));

    try {
      await _rec.pause();
    } catch (_) {
      // 个别 ROM 的 pause 会把 AudioRecord 一起关掉，继续时按重建流处理。
      _pcmSub = null;
    }

    // 文件模式没有 VAD，尾巴要等 stop 拿到完整文件再整段识别。
    if (!_fileMode) {
      // 缓冲里那半句：有声够 600ms 说明用户确实在说话，交出去让 ASR 出字；
      // 太短的（咳嗽、碰麦、单个语气词）直接丢，否则每暂停一次就多一条残句。
      // 丢弃用 discardPending 而不是 reset：噪声底要留着，否则继续后头几帧
      // 重新自适应，容易吞掉开头半个字。
      if (_vad.pendingVoicedMs >= 600) {
        _vad.flush();
      } else {
        _vad.discardPending();
      }
    }

    // 队列空了就没有需要保活的东西：撤通知、放唤醒锁，别让一条「正在翻译」
    // 的常驻通知挂在那儿耗电。还有句子在识别时必须留着服务 —— 进程一旦降回
    // cached，Android 12+ 会把它冻住，排空队列就永远等不到了。
    if (_segments.isEmpty && _worker == null) {
      unawaited(MicForeground.stop());
    } else {
      unawaited(MicForeground.update('已暂停 · 正在识别最后几句'));
    }
  }

  /// 继续：重新拿到麦克风，计时接着上次的走。
  ///
  /// 这里**不**重置 `_vad` / `_segments` / `_seconds` —— 那是「新会话」的
  /// 初始化逻辑，继续用会把已攒的缓冲和计时清掉。
  Future<void> _resumeRecording() async {
    if (_recState != 'paused') return;
    // 先要意图再开流：_reopenMic 里若走重建，onDone/onError 的恢复逻辑要能认
    // 「现在确实在录」。
    _micWanted = true;
    // 用户亲手点「继续」= 明确要求重来，重建预算必须给满，不能带着上一轮的
    // 失败次数进来。
    _micRebuilds = 0;
    _lastRebuildAt = null;
    _instantRestarts = 0;
    final ok = await _reopenMic();
    if (!mounted) return;
    if (!ok) {
      _micWanted = false;
      final hintKey = await MicPermission.failureKey();
      if (!mounted) return;
      _toast(context.t(hintKey));
      return; // 停在 paused，用户可再点一次
    }
    setState(() => _recState = 'recording');
    _startTimer();
    _startWatchdog();
    unawaited(MicForeground.update('正在同声传译'));
    unawaited(diagLog('listen: 继续（复用流）'));
  }

  /// 订阅一条新的 PCM 流。
  ///
  /// 三个回调都要接：`onData` 刷新「还活着」的时间戳，`onError` 与 `onDone`
  /// 都走同一套恢复逻辑。**旧实现只写了 `onError: (_) {}`**，等于把「录音已经
  /// 死了」这件事整个吞掉 —— 用户看到的是「界面还在录，却再也不出字」。
  void _attachStream(Stream<Uint8List> stream) {
    // 代号守卫：`_pcmSub?.cancel()` 是异步的，旧流在被取消完成前仍可能吐一条
    // onDone。那时新流已经挂上，回调却会去 `_recoverMic` 把**好的新流**停掉 ——
    // 实测每次「页面重建后第一次开麦」都会在 3~4 ms 后冒出 `重建麦 #1
    // reason=done`，白丢 0.8 s 探测音频，用户表现为「刚点麦就断一下」。
    final gen = ++_streamGen;
    _streamOpenedAt = DateTime.now();
    unawaited(_pcmSub?.cancel());
    _lastPcmAt = DateTime.now();
    _pcmSub = stream.listen(
      (bytes) {
        if (gen != _streamGen) return;
        final now = DateTime.now();
        _lastPcmAt = now;
        // 有音频进来 = 这次开流是真的成了，把「刚开就结束」的连续计数销掉。
        if (_instantRestarts != 0) _instantRestarts = 0;
        // 音频真的回来了：撑过 [MicHealth.forgetAfter] 就把重建次数清零。
        // 这是「用着用着突然停了」的核心修复 —— 没有衰减，三次抖动就终身用完。
        if (_micHealth.shouldForget(_micRebuilds, _lastRebuildAt, now)) {
          debugPrint(
            '[listen] 录音流稳定 '
            '${MicHealth.forgetAfter.inSeconds}s，重建次数清零',
          );
          _micRebuilds = 0;
          _lastRebuildAt = null;
        }
        _vad.add(pcm16ToFloat32(bytes));
      },
      // 单块解码失败不该终止整场录音，VAD 会自然地把这段当静音；
      // 但整条流报错就别装作没看见了。
      onError: (Object err) {
        if (gen != _streamGen) return;
        debugPrint('[listen] pcm stream error: $err');
        unawaited(_recoverMic('error'));
      },
      onDone: () {
        if (gen != _streamGen) return;
        debugPrint('[listen] pcm stream done');
        final openedAt = _streamOpenedAt;
        // 刚打开就结束：iOS 上音频会话还没激活完就收到了收尾事件，重开一条就好。
        // 这种「首开即断」不该消耗「一场最多救三次」的预算 —— 它不是流坏了，
        // 是第一次激活没成，紧跟着重开基本都成功（实测 800 ms 内就出音频）。
        if (_micHealth.diedImmediately(openedAt, DateTime.now())) {
          final aliveMs = openedAt == null
              ? -1
              : DateTime.now().difference(openedAt).inMilliseconds;
          // 免费重开必须有上限（见 [_instantRestarts]）：连着几次都是「开完立刻
          // 结束」说明音频会话是真坏了，再免费重开只是原地打转。
          final free = _instantRestarts < maxInstantRestarts;
          _instantRestarts++;
          unawaited(
            diagLog(
              'listen: 流刚开就结束 ${aliveMs}ms，'
              '${free ? '立即重开' : '连续 $maxInstantRestarts 次，改走重建'}',
            ),
          );
          unawaited(_recoverMic('done-fast', free: free));
          return;
        }
        unawaited(_recoverMic('done'));
      },
      cancelOnError: false,
    );
  }

  /// 丢掉旧流、重新开一条。
  Future<bool> _startFreshStream() async {
    try {
      final stream = await _rec.startStream(kSpeechRecordConfig);
      _attachStream(stream);
      return true;
    } catch (e) {
      debugPrint('[listen] startStream failed: $e');
      return false;
    }
  }

  /// 等一段时间，看这段时间里有没有新的 PCM 进来。
  ///
  /// `resume()` 返回成功不代表真有音频：流已经死掉时 `record` 不会抛，
  /// 只是继续沉默。只有「时间戳有没有前进」能区分。
  ///
  /// 每 50ms 看一次，拿到数据立刻返回 —— 流是好的时候「继续」几乎无感；
  /// 只有真死了才等满 [window]。
  Future<bool> _probeAudio(Duration window) async {
    final before = _lastPcmAt;
    final done = Completer<bool>();
    final poll = Timer.periodic(const Duration(milliseconds: 50), (t) {
      if (done.isCompleted) {
        t.cancel();
        return;
      }
      if (_micHealth.advanced(before, _lastPcmAt)) done.complete(true);
    });
    final timeout = Timer(window, () {
      if (!done.isCompleted) done.complete(false);
    });
    final ok = await done.future;
    poll.cancel();
    timeout.cancel();
    return ok;
  }

  /// 听译页的提示统一浮在录音条**上方**。
  ///
  /// [ListenRecordBar.totalHeight] 是 196，而 [showProtoToast] 默认的 bottom 110
  /// 正好落在录音条内部，把「暂停 / 继续」两个字盖住 —— 用户正在看的按钮被挡，
  /// 比不提示更糟。这里固定抬高到录音条之上。
  void _toast(String message) => showProtoToast(
    context,
    message,
    bottom: ListenRecordBar.totalHeight + 16,
  );

  void _startWatchdog() {
    _watchdog?.cancel();
    // 记住「这一跳本该什么时候到」，用来识别主 isolate 被解码占住的时段。
    var nextTick = DateTime.now().add(_watchdogTick);
    _watchdog = Timer.periodic(_watchdogTick, (_) {
      final now = DateTime.now();
      final scheduled = nextTick;
      nextTick = now.add(_watchdogTick);
      if (!mounted || !_micWanted || _saving || _micRebuilding) return;
      if (_ttsBusy) {
        // 正在念译文：这段静音是播报造成的，不是麦克风坏了，不能判死。
        // 但「哑了多久」要记下来 —— 只有这个数字能证明输入是否真被播报掐掉。
        if (!_ttsSilentLogged) {
          final gap = now.difference(_lastPcmAt ?? now).inMilliseconds;
          if (gap >= fastSilenceLimit.inMilliseconds) {
            _ttsSilentLogged = true;
            unawaited(diagLog('listen: 播报期间录音已静音 ${gap}ms'));
          }
        }
        return;
      }
      if (_micHealth.stalled(scheduled, now)) {
        // 这一跳迟到了：刚才在解码，根本没在观测，不能据此判死流。
        _lastPcmAt = now;
        return;
      }
      // 播报刚结束的那几秒按 1.5 s 判死（见 [_fastWatchUntil]），其余时间仍是 3 s。
      final fast = _fastWatchUntil != null && now.isBefore(_fastWatchUntil!);
      if (!_micHealth.isDead(
        _lastPcmAt,
        now,
        limit: fast ? fastSilenceLimit : null,
      )) {
        return;
      }
      unawaited(_recoverMic('silent'));
    });

    // 观测窗口：只读 VAD 的计数，不影响任何判定。
    _vadStat?.cancel();
    _vad.resetStats();
    _vadStat = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted || !_micWanted) return;
      final s = _vad.stats;
      final last = _lastPcmAt;
      final gapMs = last == null
          ? -1
          : DateTime.now().difference(last).inMilliseconds;
      unawaited(
        diagLog(
          'vad: 10s 帧=${s.frames} 峰值=${s.peak.toStringAsFixed(3)} '
          '阈值=${s.threshold.toStringAsFixed(3)} 噪声=${s.noise.toStringAsFixed(3)} '
          '语音帧=${s.voicedFrames} 切句=${s.segments} 弃=${s.dropped} '
          '弃最长=${s.droppedMs}ms '
          '上次音频=${gapMs < 0 ? '无' : '${gapMs}ms 前'}',
        ),
      );
      // 「有帧但全静音」：正常说话峰值 ≥ 0.02，环境静音只有 0.003~0.006，
      // 0.01 这条线两头都不会踩。连续两个窗口（约 20 秒）都这样才算，
      // 免得把「刚开麦还没说话」误判成故障。
      if (s.frames > 0 && s.peak < 0.01) {
        _silentWindows++;
        if (_silentWindows >= 2 && !_warnedNoInput) {
          _warnedNoInput = true;
          unawaited(
            diagLog(
              'listen: 连续 ${_silentWindows * 10}s 无音频输入 '
              '峰值=${s.peak.toStringAsFixed(4)} 帧=${s.frames} → 提示用户',
            ),
          );
          if (mounted) _toast(context.t('listen.noAudioInput'));
        }
      } else {
        _silentWindows = 0;
        _warnedNoInput = false;
      }
      _vad.resetStats();
    });
  }

  void _stopWatchdog() {
    _watchdog?.cancel();
    _watchdog = null;
    _vadStat?.cancel();
    _vadStat = null;
    // 快速窗口只在「本场录音还在跑」时有意义：停止/离开页面后必须清掉，
    // 否则下次开新会话的第一跳会带着上一场的收紧阈值进来。
    _fastWatchUntil = null;
  }

  /// 录音流没了：能救就救，救不动就明说断开。
  ///
  /// 触发来源三种：看门狗发现长时间没数据、流报错、流正常结束。都走同一条路，
  /// 因为对用户来说没区别 —— 都是「麦克风不出声了」。
  ///
  /// [free] 用于「流刚打开就结束」：那是首次激活音频会话失败，重开一条即可，
  /// 不该占用 [MicHealth.maxRebuilds] 的预算，也不该在日志里冒充一次「重建」。
  Future<void> _recoverMic(String reason, {bool free = false}) async {
    if (!mounted || !_micWanted || _saving || _micRebuilding) return;
    // 文件回退模式没有流可重建，交给 stop() 时整段识别。
    if (_fileMode) return;

    if (!free && !_micHealth.canRebuild(_micRebuilds)) {
      // 连续救不回来：停止假装在录，让用户自己决定要不要继续。
      debugPrint('[listen] mic lost after $_micRebuilds rebuilds ($reason)');
      unawaited(
        diagLog('listen: 麦放弃 reason=$reason 已重建=$_micRebuilds → 退到「已暂停」'),
      );
      _micWanted = false;
      _stopWatchdog();
      unawaited(_pcmSub?.cancel());
      _pcmSub = null;
      // 次数必须清零。否则用户点「继续」拿回麦克风后，第一次静音判断就发现
      // canRebuild 仍是 false，立刻又判死 —— 表现就是「点了继续也不出字」。
      _micRebuilds = 0;
      _lastRebuildAt = null;
      if (mounted) {
        setState(() => _recState = 'paused');
        // 「麦克风已断开」是排障信息，不是产品文案：release 包里一律不弹，
        // 界面退回「已暂停」让用户自己点继续就够了。
        if (kDebugMode) _toast(context.t('listen.micLost'));
      }
      return;
    }

    _micRebuilding = true;
    if (!free) {
      _micRebuilds++;
      _lastRebuildAt = DateTime.now();
    }
    debugPrint('[listen] mic recover #$_micRebuilds ($reason) free=$free');
    unawaited(
      diagLog(
        free
            ? 'listen: 立即重开 reason=$reason'
            : 'listen: 重建麦 #$_micRebuilds reason=$reason',
      ),
    );
    try {
      unawaited(_pcmSub?.cancel());
      _pcmSub = null;
      // stop 在流式模式下可能抛（没有文件可给），失败不影响后面的重建。
      try {
        await _rec.stop();
      } catch (_) {}
      // 给 AVAudioSession 一点释放时间。stop 返回不等于系统已经把会话交还，
      // 紧接着 startStream 会拿到一条「立刻就结束」的流（就是上面 done-fast 的成因）。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (await _startFreshStream()) {
        // `startStream` 不抛 ≠ 真有音频，探一小段把结论写进日志：
        // 下次再出现「自动停」，日志能直接区分「重建失败」还是「重建成功但没声音」。
        final live = await _probeAudio(const Duration(milliseconds: 800));
        debugPrint('[listen] mic recovered #$_micRebuilds live=$live');
        unawaited(diagLog('listen: 重建麦结果 live=$live'));
        if (live) {
          // **救活了就把账销掉**。give-up 要防的是「怎么救都救不回来」，
          // 不是「救回来了但过一会儿又哑」—— 后者是播报/路由的正常副作用，
          // 每次都算一次失败的话，一次长会话必然累加到 3 次然后停住。
          _micRebuilds = 0;
          _lastRebuildAt = null;
          // 自愈成功是内部动作，用户不该看见「麦克风已重连」这种系统话术 ——
          // 客户演示时它还会正好压在暂停按钮上。只在调试包里弹。
          if (kDebugMode && mounted) _toast(context.t('listen.micReconnected'));
        }
      } else {
        debugPrint('[listen] startStream 仍失败，交给下一次看门狗');
      }
    } finally {
      _micRebuilding = false;
    }
  }

  /// 重新拿到录音输入。返回 false 表示这次没成功（保持「已暂停」）。
  Future<bool> _reopenMic() async {
    if (_fileMode) {
      try {
        await _rec.resume();
        return true;
      } catch (_) {
        return false;
      }
    }
    // 先试 resume。但**resume 成功不等于有声音**：流已经死掉时 record 不会抛，
    // 界面回到「录音中」，实际一个字节都没有 —— 用户「暂停再继续」之后彻底
    // 没反应，就是这么来的。所以 resume 之后必须探一次有没有真数据。
    if (_pcmSub != null) {
      try {
        await _rec.resume();
        if (await _probeAudio(const Duration(milliseconds: 600))) return true;
        debugPrint('[listen] resume 没有数据，改为重建流');
      } catch (_) {
        // 暂停期间蓝牙路由被别的应用抢走时 resume 会抛
        // RecordResumeNoDeviceException —— 拿不回来，只能重建一条流。
      }
      unawaited(_pcmSub?.cancel());
      _pcmSub = null;
    }
    // 重建后 VAD 与计时都不动：用户感知上只是「继续」。
    return _startFreshStream();
  }

  /// 收尾：录音中就暂停（把已采到的尾巴冲到文件里）。**不做导航**。
  ///
  /// 与 [_leavePage] 分开，是因为宿主从 SDK 外面退出时也要停麦，
  /// 但不该动宿主的导航栈（见 `KunjingAiRouter.close()`）。
  Future<void> _teardown() async {
    if (_recState == 'recording') await _pauseRecording();
    // 离开页面就断掉接力链：ASR 引擎是进程级单例，留着上下文等于让下一场
    // （可能是完全不同的语种方向）接着上一场的话题猜字。
    _asr.resetContext();
  }

  /// 离开页面（左上角返回 / 系统返回键）。
  ///
  /// 必须先暂停再走保存确认：确认框是盖在页面上的，不停麦克风的话用户对着框
  /// 说话会被继续录进去。用户点「取消」留在页面时停在「已暂停」，点一下就能
  /// 继续 —— 不做自动恢复，否则会变成「我明明取消了怎么还在录」。
  Future<void> _leavePage() async {
    await _teardown();
    if (!mounted) return;
    await AppNav.back(context, from: AppRoutes.listen);
  }

  Future<void> _recognizeFileFallback() async {
    String? path;
    try {
      path = await _rec.stop();
    } catch (_) {
      path = _recPath;
    }
    if (!mounted) return;
    final p = path ?? _recPath;
    if (p == null) return;
    final pair = AppScope.of(context).langPair(AppRoutes.listen);
    try {
      final wav = await WavData.readFile(p);
      if (wav.pcm.isEmpty) return;
      final r = await _asr.transcribe(
        wav.pcm,
        srcLang: pair.$1,
        onPartial: (text, _) {
          if (!mounted) return;
          setState(() => _partial = text);
          _followEnd();
        },
      );
      if (!mounted || r.text.isEmpty) return;
      var mt = '';
      try {
        final t = await _pipeline.translateText(
          r.text,
          sourceLang: pair.$1,
          targetLang: pair.$2,
        );
        if (t.failure == TranslateFailure.modelMissing) {
          _promptMissingLang(t.missingLang ?? pair.$2);
        }
        mt = t.translation ?? '';
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _bubbles.add((
          id: _nextBubbleId++,
          src: r.text,
          mt: mt.isEmpty ? '—' : mt,
        ));
        _partial = null;
      });
      _followEnd(force: true);
    } catch (_) {
      if (mounted) _toast(context.t('listen.recFailed'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 系统返回键 / 侧滑手势默认直接 pop，会绕过 AppNav 的「保存到历史」确认，
    // 麦克风也还开着。统一拦下来走 [_leavePage]。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_leavePage());
      },
      child: ProtoBackground(child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              ProtoTopNav(
                title: context.t('listen.title'),
                from: AppRoutes.listen,
                showConnBadge: true,
                connected: AppScope.of(context).deviceConnected,
                // 离开前先停麦克风，再让 AppNav 去弹保存确认。
                onBack: _leavePage,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.bodyPadH,
                  ),
                  child: Column(
                    children: [
                      AnimatedBuilder(
                        animation: AppScope.of(context),
                        builder: (context, _) {
                          final pair = AppScope.of(context)
                              .langPair(AppRoutes.listen);
                          return LangBar(
                            src: _langName(pair.$1),
                            tgt: _langName(pair.$2),
                            swappable: false,
                            onTapSrc: () => _pickLang(true),
                            onTapTgt: () => _pickLang(false),
                            onSwap: () =>
                                AppScope.of(context)
                                    .swapLangs(AppRoutes.listen),
                          );
                        },
                      ),
                      Expanded(
                        child: _bubbles.isEmpty && _partial == null
                            // 原型 .bub-wrap(margin-top 16) + .empty-tip(padding 48/20)：贴顶不居中
                            ? Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  20,
                                  64,
                                  20,
                                  0,
                                ),
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: Text(
                                    context.t('listen.empty'),
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 13, color: p.t3),
                                  ),
                                ),
                              )
                            : ListView.separated(
                                controller: _scroll,
                                // 处理中把流式中间结果当成最后一条临时气泡。
                                itemCount:
                                    _bubbles.length +
                                    (_partial == null ? 0 : 1),
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 14),
                                itemBuilder: (_, i) {
                                  if (i >= _bubbles.length) {
                                    // 这一句还在识别：`_partial` 是空串（占位），字要
                                    // 1~2 秒才流出来。直接画空串就是一张空白卡片，
                                    // 所以这里换成「识别中…」的弱色占位，并去掉喇叭。
                                    final text = _partial!.trim();
                                    final waiting = text.isEmpty;
                                    return ChatBubble(
                                      src: waiting
                                          ? context.t('listen.recognizing')
                                          : _partial!,
                                      // 译文还没出来：留空由原型占位样式兜住，
                                      // 不要写「…」——那会被念成一句话。
                                      mt: '',
                                      muted: waiting,
                                      onSpeak: null,
                                    );
                                  }
                                  // 先取出这条：手势回调是延迟执行的，直接闭包
                                  // `_bubbles[i]` 在列表被裁剪后会指向别的一条。
                                  final b = _bubbles[i];
                                  // 目标语是「仅文字」那 4 种时喇叭置灰，点击仍弹说明。
                                  final tgtLang = AppScope.of(context)
                                      .langPair(AppRoutes.listen)
                                      .$2;
                                  // 译文还在路上（先上屏的那一步）：没有可念的文本，
                                  // 喇叭必须哑掉 —— 否则点下去是拿空串去合成。
                                  final pending = b.mt.isEmpty;
                                  return ChatBubble(
                                    src: b.src,
                                    mt: b.mt,
                                    textOnly: !canSpeakLang(tgtLang),
                                    // 按 id 匹配播报状态：同一句出现两条时，
                                    // 只有真正在念的那条会变成波形。
                                    speakTag: b.id,
                                    onSpeak: pending
                                        ? null
                                        : () => speakText(
                                            context,
                                            b.mt,
                                            // 译文是目标语言，拉丁系靠这个提示才分得出 en/es/fr/it/pt。
                                            lang: tgtLang,
                                            tag: b.id,
                                          ),
                                  );
                                },
                              ),
                      ),
                      ListenRecordBar(
                        state: _recState,
                        seconds: _seconds,
                        queued: _queued,
                        idleLabelKey: _asrHintKey,
                        saving: _saving,
                        // 语音模型冷启动要几秒，静态话筒看不出在干活。
                        loading: _asrLoading,
                        onTap: _toggleRecording,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      )),
    );
  }

  /// 底部提示行的文案键：加载中 > 不可用原因 > 就绪。
  String get _asrHintKey {
    if (_asrLoading) return 'listen.asrLoading';
    if (_asrReady) return 'listen.start';
    return switch (_asrIssue) {
      'broken' => 'listen.asrBroken',
      'failed' => 'listen.asrFailed',
      _ => 'listen.asrMissing',
    };
  }
}
