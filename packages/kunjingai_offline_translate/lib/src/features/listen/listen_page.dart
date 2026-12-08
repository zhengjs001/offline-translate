import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/device_port.dart';
import '../../core/speak_action.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/mic_foreground.dart';
import '../../core/rec_config.dart';
import '../../core/promo_shots.dart';
import '../../core/text_utils.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/asr/asr_filter.dart';
import '../../engine/asr/asr_service.dart';
import '../../engine/asr/onnx_asr_engine.dart';
import '../../engine/asr/vad.dart';
import '../../engine/asr/wav.dart';
import '../../engine/mlkit_engine.dart';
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
    softCutMs: 4500,
    maxSegmentMs: 6000,
    overlapMs: 200,
  );

  /// 实时 PCM 流；为 null 表示当前走的是「录音到文件」的回退路径。
  StreamSubscription<Uint8List>? _pcmSub;

  /// 最后一次收到 PCM 数据的时刻。
  ///
  /// 录音流死掉时**不会报错、也不会结束**（`AudioRecord` 变成 DEAD_OBJECT 后
  /// `record` 插件只是不再推数据），而录音状态和计时器都还在跑 —— 界面看起来
  /// 一切正常，实际麦克风早就哑了。只能靠「多久没数据」这一个信号判断。
  DateTime? _lastPcmAt;

  /// 录音流看门狗：录音中每秒核对一次 [_lastPcmAt]。
  Timer? _watchdog;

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

  /// 正在重建流 —— 看门狗和「继续」可能同时发现流死了，别重复重建。
  bool _micRebuilding = false;

  /// 「用户希望麦克风在工作」。
  ///
  /// 不能拿 `_recState` 判断：`_startRecording` 里流是先开、状态后设，
  /// 这中间的 onDone/onError 会被误判成「没在录」而放过。暂停、保存、离开页面
  /// 都会把它置 false，自动重建只在这个标志为 true 时才动手。
  bool _micWanted = false;

  /// 多久没有 PCM 就判定流已死、一场录音最多自动重建几次。
  ///
  /// 判据本身在 [MicHealth]（纯函数、可单测），这里只放实例。
  static const MicHealth _micHealth = MicHealth();

  /// 看门狗检查间隔。
  static const Duration _watchdogTick = Duration(seconds: 1);

  /// 待识别的句子队列。ASR 会话是单例（同时只能跑一句、且要串行用 KV 缓存），
  /// 所以只能排队，不能并发。
  final List<Float32List> _segments = [];
  Future<void>? _worker;
  int _queued = 0;

  /// 背压阈值：最多排 2 句、或排队音频累计 8 秒，再多就丢最旧的。
  ///
  /// 为什么必须有：识别是 0.29s/token 的串行队列，说话却可以一直说。不设上限时
  /// 队列只进不出，延迟一路滚雪球 —— 用户看到的「实时翻译」其实是几十秒前的
  /// 自己，而且永远追不上。宁可跳段，也不让延迟发散。
  static const ListenQueue _queue = ListenQueue();

  /// 「已跳过一段」的提示只弹一次，否则连续说话会一直弹。
  bool _skipToastShown = false;

  // 录音器延迟创建：进页面就 new 会在没有插件的环境（桌面/测试）抛 MissingPluginException，
  // 而且用户可能只是来看看，没必要提前占麦克风通道。
  AudioRecorder? _recorder;
  AudioRecorder get _rec => _recorder ??= AudioRecorder();

  /// ASR 会话是**进程级共享**的（见 [AsrService]）：面对面页也用同一份，
  /// 各建一个会白占 750MB。
  OnnxAsrEngine get _asr => AsrService.instance.engine;

  final TranslatorEngine _mt = MlkitTranslatorEngine();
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
    final r = await TtsService.instance.speak(text, lang: lang, tag: tag);
    _warnOnce(r);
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

  /// 自动播报的失败提示只弹一次。
  ///
  /// 自动播报最大的坑是**静默失败**：资源包没下、目标语种没有可用引擎 ——
  /// 全都表现为「识别翻译都正常，就是没声音」，用户完全
  /// 无从判断该去修什么。手动喇叭按钮会弹 toast，自动路径没人点按钮，就得
  /// 自己说一次；但不能每句都弹（一场会几十句，屏幕会被 toast 糊满）。
  bool _speakWarned = false;

  void _warnOnce(TtsOutcome r) {
    if (_speakWarned || !mounted) return;
    final String? key = switch (r) {
      TtsOutcome.noModel => 'toast.ttsMissing',
      TtsOutcome.unsupported => 'toast.ttsUnsupported',
      TtsOutcome.failed => 'toast.ttsFail',
      _ => null,
    };
    if (key == null) return;
    _speakWarned = true;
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

  @override
  void initState() {
    super.initState();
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
    }
    // 播报用的 TTS 是另一个 232MB 的会话，和 ASR 并行预热，别等点喇叭才建。
    TtsService.instance.warmUp();
    // 翻译器也提前建好（见 [_warmUpTranslate]）。放到首帧之后：它要读 AppScope，
    // 而 initState 阶段还拿不到 InheritedWidget。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_warmUpTranslate());
    });
    // 共享的 ASR 实例可能在别的页面被预热/加载失败，状态变了这里要重绘
    // （底部提示行、按钮可用性都依赖它）。
    AsrService.instance.addListener(_onAsrChanged);
    // 播报开始/结束都要知道：播报期间不判录音死活，播报一结束立刻自检。
    TtsService.instance.speaking.addListener(_onTtsSpeaking);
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
    if (busy) return;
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

  /// 存真实气泡到历史：一句一行，记录详情按同声听译的气泡样式还原。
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
    final isEn = AppStrings.of(context).isEn;
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hhmm = '${two(now.hour)}:${two(now.minute)}';
    state.addHistory(HistoryEntry(
      type: '同声听译',
      summary: '同声听译 · ${Languages.label(pair.$1, isEn: isEn)}→${Languages.label(pair.$2, isEn: isEn)}',
      meta: '${_bubbles.length} 句 · $hhmm',
      src: _bubbles.first.src,
      mt: _bubbles.first.mt,
      key: 'listen-${now.millisecondsSinceEpoch}',
      srcLang: pair.$1,
      tgtLang: pair.$2,
      lines: [
        for (final b in _bubbles) HistoryLine(src: b.src, mt: b.mt),
      ],
    ));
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
      unawaited(_scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      ));
    });
  }

  bool _isNearBottom() {
    if (!_scroll.hasClients) return true; // 还没建出来（空态）：当然要贴底
    final p = _scroll.position;
    return p.maxScrollExtent - p.pixels <= 80;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppNav.unregisterUnsaved(AppRoutes.listen);
    AsrService.instance.removeListener(_onAsrChanged);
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
      await _pipeline.translateText('你好', sourceLang: pair.$1, targetLang: pair.$2);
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
      state.setLang(AppRoutes.listen, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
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

  Future<void> _startRecording() async {
    if (!_asrReady) {
      _toast(context.t(_asrHintKey));
      if (!_asrLoading) _warmUpAsr();
      return;
    }
    // 缺翻译语言包就别开麦：等用户说完一整句、译文翻不出来才弹窗，那一句
    // 白说了（气泡里留个「—」，用户还得重说）。拍照 / 文字页在点「翻译」时
    // 就拦，这里对齐成「点麦就拦」。返回 false 时弹窗已经弹过，用户去下载
    // 期间不开麦 —— 录了也是白录。
    final precheckPair = AppScope.of(context).langPair(AppRoutes.listen);
    if (!await ensureLangPacksReady(
      context,
      src: precheckPair.$1,
      tgt: precheckPair.$2,
      engine: _mt,
    )) {
      return;
    }
    if (!mounted) return;
    try {
      if (!await _rec.hasPermission()) {
        if (mounted) _toast(context.t('listen.micDenied'));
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

      // 优先走实时 PCM 流：VAD 要跟得上说话，只有流能拿到「边录边到」的样本。
      try {
        final stream = await _rec.startStream(kSpeechRecordConfig);
        _attachStream(stream);
        // 上一次可能走过文件回退，路径不清会让 [_fileMode] 误判。
        _recPath = null;
      } catch (_) {
        // 少数机型 / 定制 ROM 不提供流式录音：退回「录到文件、结束时整段识别」。
        // 体验降级但不至于完全不能用。
        _pcmSub = null;
        final tmp = await getTemporaryDirectory();
        final path = '${tmp.path}/listen_${DateTime.now().millisecondsSinceEpoch}.wav';
        await _rec.start(
          kSpeechFileRecordConfig,
          path: path,
        );
        _recPath = path;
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
    } catch (_) {
      _micWanted = false;
      if (mounted) _toast(context.t('listen.recFailed'));
    }
  }

  /// VAD 收出一句：入队，交给串行 worker 识别。
  void _enqueueSegment(Float32List seg) {
    _segments.add(seg);
    _dropBacklog();
    _queued = _segments.length;
    if (mounted) setState(() {});
    _pump();
  }

  /// 队列过多就丢最旧的未识别段（只保留最新的一两句）。
  ///
  /// 丢的是「还没开始识别」的，正在识别的那一句不受影响 —— 打断它等于白烧一遍
  /// CPU，结果还会丢。
  void _dropBacklog() {
    final drop = _queue.dropCount([for (final s in _segments) s.length]);
    if (drop == 0) return;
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
      final seg = _segments.removeAt(0);
      if (mounted) {
        setState(() {
          _queued = _segments.length;
          _partial = '';
        });
      }
      await _recognizeOne(seg);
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
        return await _asr.transcribe(pcm, srcLang: srcLang, onPartial: onPartial);
      } catch (e) {
        if (attempt >= 2) rethrow;
        debugPrint('[listen] asr 第 $attempt 次失败，重试：$e');
        // 给引擎一拍时间收尾（上一个 finally 正在释放 KV）。
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  }

  /// 识别一句 → 翻译 → 上屏。任何一步失败都只影响这一句，不打断后面的队列。
  Future<void> _recognizeOne(Float32List pcm) async {
    // 源语必须在识别**之前**拿到：它要传给 ASR 强制出字（说了泰语也按英语解），
    // 翻译那一层同样用它，两处用同一份 pair，避免中途改语言时两边不一致。
    final pair = AppScope.of(context).langPair(AppRoutes.listen);
    String src;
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
    } catch (e) {
      // 以前这里是空 catch，一句话凭空消失、连日志都没有。留痕才能区分
      // 「模型没听清」和「引擎真的报错了」。
      debugPrint('[listen] asr failed: $e');
      return;
    }
    if (!mounted || src.isEmpty) return;
    // 软切/硬切点上有 200ms 重叠音频，切点那个字会被识别两遍（上一句结尾 +
    // 本句开头）。按「上一句后缀 == 本句前缀」裁掉重复的那一半；
    // 整句都是重复的（切点恰好落在同一处）就丢掉，别再上屏一条同样的。
    final prev = _bubbles.isEmpty ? '' : _bubbles.last.src;
    final trimmed = TextUtils.stripRepeatedPrefix(prev, src);
    if (trimmed.isEmpty) return;
    src = trimmed;
    // VAD 只判能量，而生成式 ASR 对「有声但没字」的段也必吐一串字
    // （「嗯」「系统」这类高频词）。段特征 + 文本两层兜住，别让幻觉进翻译和播报。
    final why = AsrGate.instance.reject(pcm, src);
    if (why != null) {
      debugPrint('[listen] 丢弃非语音段 $why ← "$src"');
      return;
    }
    var mt = '';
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
    } catch (_) {
      // 无 GMS / 引擎异常：保留原文，译文留空由气泡占位。
    }
    if (!mounted) return;
    final text = mt.isEmpty ? '—' : mt;
    final id = _nextBubbleId++;
    setState(() {
      _bubbles.add((id: id, src: src, mt: text));
      _partial = null;
    });
    // 新记录必须露出来：即使用户正在往上翻，这一句也要给到眼前。
    _followEnd(force: true);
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
    final st = AppScope.of(context);
    if (st.deviceConnected) {
      _speaker.submit(text, lang, tag);
      return;
    }
    // 蓝牙没连着不代表没戴耳机：有线 / USB-C 耳机不在蓝牙体系里，要看系统当前
    // 的音频输出路由。少这一步，有线耳机用户就会「接了耳机还是没有播报」。
    unawaited(_speakIfWired(st.device, text, lang, tag));
  }

  /// 这一页麦克风常开、边录边播，外放会被同一台手机的麦克风录进下一句，
  /// 所以只在「确实接了外接音频」时才念。判据交给宿主注入的 [DevicePort]：
  ///
  /// * 宿主没接端口（`device == null`，客户 App 的常态）——**照念**。
  ///   不知道有没有耳机时，不念等于功能没了；串音是听感问题，静音是功能问题，
  ///   这里选后者。
  /// * 宿主接了端口 —— 按真实音频路由判：蓝牙、有线、USB-C 耳机都算，
  ///   光看「蓝牙连着没有」会让有线耳机用户永远等不到播报。
  Future<void> _speakIfWired(
    DevicePort? device,
    String text,
    String lang,
    Object tag,
  ) async {
    if (device != null && !await device.hasExternalAudio()) return;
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
    final ok = await _reopenMic();
    if (!mounted) return;
    if (!ok) {
      _micWanted = false;
      _toast(context.t('listen.recFailed'));
      return; // 停在 paused，用户可再点一次
    }
    setState(() => _recState = 'recording');
    _startTimer();
    _startWatchdog();
    unawaited(MicForeground.update('正在同声传译'));
  }

  /// 订阅一条新的 PCM 流。
  ///
  /// 三个回调都要接：`onData` 刷新「还活着」的时间戳，`onError` 与 `onDone`
  /// 都走同一套恢复逻辑。**旧实现只写了 `onError: (_) {}`**，等于把「录音已经
  /// 死了」这件事整个吞掉 —— 用户看到的是「界面还在录，却再也不出字」。
  void _attachStream(Stream<Uint8List> stream) {
    unawaited(_pcmSub?.cancel());
    _lastPcmAt = DateTime.now();
    _pcmSub = stream.listen(
      (bytes) {
        final now = DateTime.now();
        _lastPcmAt = now;
        // 音频真的回来了：撑过 [MicHealth.forgetAfter] 就把重建次数清零。
        // 这是「用着用着突然停了」的核心修复 —— 没有衰减，三次抖动就终身用完。
        if (_micHealth.shouldForget(_micRebuilds, _lastRebuildAt, now)) {
          debugPrint('[listen] 录音流稳定 '
              '${MicHealth.forgetAfter.inSeconds}s，重建次数清零');
          _micRebuilds = 0;
          _lastRebuildAt = null;
        }
        _vad.add(pcm16ToFloat32(bytes));
      },
      // 单块解码失败不该终止整场录音，VAD 会自然地把这段当静音；
      // 但整条流报错就别装作没看见了。
      onError: (Object err) {
        debugPrint('[listen] pcm stream error: $err');
        unawaited(_recoverMic('error'));
      },
      onDone: () {
        debugPrint('[listen] pcm stream done');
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
  void _toast(String message) =>
      showProtoToast(context, message, bottom: ListenRecordBar.totalHeight + 16);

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
        // 正在念译文：这段静音是播报造成的，不是麦克风坏了。
        _lastPcmAt = now;
        return;
      }
      if (_micHealth.stalled(scheduled, now)) {
        // 这一跳迟到了：刚才在解码，根本没在观测，不能据此判死流。
        _lastPcmAt = now;
        return;
      }
      if (!_micHealth.isDead(_lastPcmAt, now)) return;
      unawaited(_recoverMic('silent'));
    });
  }

  void _stopWatchdog() {
    _watchdog?.cancel();
    _watchdog = null;
  }

  /// 录音流没了：能救就救，救不动就明说断开。
  ///
  /// 触发来源三种：看门狗发现长时间没数据、流报错、流正常结束。都走同一条路，
  /// 因为对用户来说没区别 —— 都是「麦克风不出声了」。
  Future<void> _recoverMic(String reason) async {
    if (!mounted || !_micWanted || _saving || _micRebuilding) return;
    // 文件回退模式没有流可重建，交给 stop() 时整段识别。
    if (_fileMode) return;

    if (!_micHealth.canRebuild(_micRebuilds)) {
      // 连续救不回来：停止假装在录，让用户自己决定要不要继续。
      debugPrint('[listen] mic lost after $_micRebuilds rebuilds ($reason)');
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
    _micRebuilds++;
    _lastRebuildAt = DateTime.now();
    debugPrint('[listen] mic recover #$_micRebuilds ($reason)');
    try {
      unawaited(_pcmSub?.cancel());
      _pcmSub = null;
      // stop 在流式模式下可能抛（没有文件可给），失败不影响后面的重建。
      try {
        await _rec.stop();
      } catch (_) {}
      if (await _startFreshStream()) {
        // `startStream` 不抛 ≠ 真有音频，探一小段把结论写进日志：
        // 下次再出现「自动停」，日志能直接区分「重建失败」还是「重建成功但没声音」。
        final live = await _probeAudio(const Duration(milliseconds: 800));
        debugPrint('[listen] mic recovered #$_micRebuilds live=$live');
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
      child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
        body: SafeArea(top: false,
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
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    AnimatedBuilder(
                      animation: AppScope.of(context),
                      builder: (context, _) {
                        final pair = AppScope.of(context).langPair(AppRoutes.listen);
                        return LangBar(
                          src: _langName(pair.$1),
                          tgt: _langName(pair.$2),
                          swappable: false,
                          onTapSrc: () => _pickLang(true),
                          onTapTgt: () => _pickLang(false),
                          onSwap: () =>
                              AppScope.of(context).swapLangs(AppRoutes.listen),
                        );
                      },
                    ),
                    Expanded(
                      child: _bubbles.isEmpty && _partial == null
                          // 原型 .bub-wrap(margin-top 16) + .empty-tip(padding 48/20)：贴顶不居中
                          ? Padding(
                              padding: const EdgeInsets.fromLTRB(20, 64, 20, 0),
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
                              itemCount: _bubbles.length + (_partial == null ? 0 : 1),
                              separatorBuilder: (_, _) => const SizedBox(height: 14),
                              itemBuilder: (_, i) {
                                if (i >= _bubbles.length) {
                                  return ChatBubble(
                                    src: _partial!,
                                    // 译文还没出来：留空由原型占位样式兜住，
                                    // 不要写「…」——那会被念成一句话。
                                    mt: '',
                                    onSpeak: null,
                                  );
                                }
                                // 先取出这条：手势回调是延迟执行的，直接闭包
                                // `_bubbles[i]` 在列表被裁剪后会指向别的一条。
                                final b = _bubbles[i];
                                // 目标语是「仅文字」那 4 种时喇叭置灰，点击仍弹说明。
                                final tgtLang = AppScope.of(context).langPair(AppRoutes.listen).$2;
                                return ChatBubble(
                                  src: b.src,
                                  mt: b.mt,
                                  textOnly: !canSpeakLang(tgtLang),
                                  // 按 id 匹配播报状态：同一句出现两条时，
                                  // 只有真正在念的那条会变成波形。
                                  speakTag: b.id,
                                  onSpeak: () => speakText(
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
      ),
    );
  }

  /// 底部提示行的文案键：加载中 > 不可用原因 > 就绪。
  String get _asrHintKey {
    if (_asrLoading) return 'listen.asrLoading';
    if (_asrReady) return 'listen.start';
    return _asrIssue == 'broken' ? 'listen.asrBroken' : 'listen.asrMissing';
  }

}
