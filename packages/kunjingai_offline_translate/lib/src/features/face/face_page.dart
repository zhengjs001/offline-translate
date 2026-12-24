import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:record/record.dart';

import '../../api/kunjingai_theme.dart';
import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/diag.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/mic_permission.dart';
import '../../core/promo_shots.dart';
import '../../core/rec_config.dart';
import '../../core/screen_awake.dart';
import '../../core/speak_action.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/asr/asr_filter.dart';
import '../../engine/asr/asr_service.dart';
import '../../engine/asr/vad.dart';
import '../../core/languages.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_service.dart';
import '../listen/mic_health.dart';
import '../shared/missing_lang.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import 'face_turn.dart';

/// 高保真原型 s-face：双向语种栏 + 双列对话气泡 + 左右双麦克风，1:1 还原。
///
/// 管线：点某一侧麦克风 → 边说边识别（VAD 切句 + token 流式，与听译同一条）→
/// 点「点击翻译」→ 收麦 → 补尾巴 → 管线 A 整段翻译 → 上屏 → **自动外放播报译文**。
///
/// 面对面和听译不同：两个人对着同一台手机，译文就是要让对面听见，所以**不接
/// 耳机、不戴耳机都直接外放**（与 [kFaceRecordConfig] 的强制外放同一口径）。
/// 听译页才需要耳机门控（[AudioRoute.hasHeadphones]）：那边麦克风常开，外放会
/// 被录进下一句。面对面是收麦之后才播，不存在这个问题。
class FacePage extends StatefulWidget {
  const FacePage({super.key});

  /// 仅测试用：进页面即处于「识别中」，用来验证浮层与「点框外关闭」的手势。
  ///
  /// 真机这段时间由 [_FacePageState._beginTurn] 建立，而它要真的打开麦克风流
  /// （单测里没有插件，`record` 会抛 MissingPluginException），所以另开一个
  /// 不碰设备的入口。只在 debug 构建下有意义，产物里这个常量恒为 false。
  @visibleForTesting
  static bool debugRecording = false;

  @override
  State<FacePage> createState() => _FacePageState();
}

class _FacePageState extends State<FacePage> with SingleTickerProviderStateMixin {
  /// 下载完成后自动补一次 ASR 加载（见 [_onPacksChanged]）。
  bool _asrRetryPending = false;
  Timer? _asrRetryTimer;
  AppState? _packsRef;

  /// 一行 = 一轮对话。`src` 是说话方原话，`mt` 是译成的对方语言，`lang` 是
  /// `mt` 的语言（左侧行是目标语、右侧行是源语，播报时不能混）。
  final List<({bool right, String src, String mt, String lang})> _rows = [];

  /// 正在收音的一侧（left / right）；null 表示没在录。
  String? _activeSide;

  /// 这一轮固化的说话方与语种方向。
  ///
  /// 收尾时 [_activeSide] 要先清空（底部按钮得立刻复原），但识别队列还在跑，
  /// 语种不能跟着一起丢 —— 否则最后半句会拿错源语，整段报废。
  String _turnSide = FaceTurn.left;
  String _turnFrom = '';
  String _turnTo = '';

  /// 已经识别完的句子，按说话顺序累积。浮层里显示它们拼起来的整段。
  final List<String> _sentences = [];

  /// 当前正在流式解码的那一句（onPartial 每解出一个 token 刷新一次）。
  String _live = '';

  /// 待识别的音频段。ASR 是进程级单例、串行执行，只能一段一段来。
  final List<Float32List> _queue = [];
  bool _draining = false;

  /// 识别 + 翻译进行中。这期间不许开新的一轮：ASR 会话是串行的，
  /// 硬插进来只会两边一起卡。
  bool _thinking = false;

  /// 已存过就不再重复写一条（页面可能还在栈里，第二次离开会再触发保存）。
  bool _saved = false;

  VadSegmenter? _vad;
  StreamSubscription<Uint8List>? _pcmSub;

  /// 最近一次收到 PCM 的时间；null = 还没收到过（刚开流那一瞬间就是这个状态，
  /// 不能当成死流，见 [MicHealth.isDead]）。
  DateTime? _lastPcmAt;

  /// 这一轮到底有没有真的收到过音频。
  ///
  /// 用来区分两种「没出字」：**麦克风没送数据**（流死了 / 被系统掐了）和
  /// **真的没人说话**。两者在界面上完全一样，但给用户的结论必须不同 ——
  /// 麦克风哑了还说「没听到声音」，等于把设备故障说成用户没开口。
  bool _turnHadAudio = false;

  /// 这一轮收到多少块 PCM、峰值多大。只在收尾时打日志：区分「流活着但全是
  /// 静音」和「流根本不动」，这两种原因的修法完全不同。
  int _pcmChunks = 0;
  double _peak = 0;

  /// 录音流健康判据与看门狗 —— 与听译页同一份实现（见 [MicHealth]）。
  ///
  /// `record` 在蓝牙路由切换 / 来电之后会让 PCM 流悄悄死掉：不抛错、不结束，
  /// 只是永远不再推数据。而这一页的计时器、波形、浮层全都还在正常跑，界面
  /// 看起来「正在收音」。没有看门狗就只能等 10 秒静音超时，然后弹一句
  /// 「没听到声音」—— 用户明明对着它说了半天。
  static const MicHealth _micHealth = MicHealth();
  static const Duration _watchdogTick = Duration(seconds: 1);
  Timer? _watchdog;

  /// 这一轮重建过几次流 / 上次重建时间（[MicHealth.shouldForget] 的账本）。
  int _micRebuilds = 0;
  DateTime? _lastRebuildAt;
  bool _micRebuilding = false;

  // 录音器延迟创建：进页面就 new 会在没有插件的环境（桌面/测试）抛
  // MissingPluginException，用户也可能只是进来看一眼。
  AudioRecorder? _recorder;
  AudioRecorder get _rec => _recorder ??= AudioRecorder();

  /// 翻译引擎**恒为 ML Kit**，不跟用户选择走 —— 本页要同时常驻 ASR
  /// （1.05 GB），再叠 Qwen3 int4 的约 542 MB 会明显推高 jetsam 风险。
  /// 详见 [AppState.voiceTranslatorEngine]。语种也因此恒为 ASR 的 28 种。
  TranslatorEngine? _mtRef;
  TranslatorEngine get _mt => _mtRef ??= AppScope.of(context).voiceTranslatorEngine;
  late final PipelineA _pipeline = PipelineA(_mt);

  /// 本页已经提示过「缺语言包」的语种（自动模式每句都失败，不节流会弹成一串）。
  final Set<String> _missingPrompted = <String>{};

  void _promptMissingLang(String code) {
    if (!mounted) return;
    if (!_missingPrompted.add(code)) return;
    unawaited(showMissingLangDialog(context, code));
  }

  /// 计时刷新（每秒一次，驱动浮层右上角的 mm:ss）。
  Timer? _tick;

  /// 5 分钟兜底：手动模式没人点按钮时会一直录下去。
  Timer? _hardStop;

  DateTime? _recStart;
  Duration _elapsed = Duration.zero;

  /// 波形起伏的驱动源。
  ///
  /// **只在录音期间 running**：静止的竖柱在真机上看着像「卡住了」，用户第一
  /// 反应是录音没在跑；但常驻 repeat 会白耗电、也会让 widget 测试里的
  /// `pumpAndSettle` 永远等不到停（无界动画）。所以由 [_beginTurn] 起、
  /// [_stopMic] 停。
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  /// 一句话都没说的起点：点下麦克风后一直不开口就自动收回。
  DateTime? _silenceSince;

  /// 浮层正文的滚动位置（内容超出 3 行时用）。
  final ScrollController _textScroll = ScrollController();

  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮（引用计数，见 ScreenAwake）。
    unawaited(ScreenAwake.hold());
    // 语音页在场期间 ASR 与 Qwen3 MT 是**共存**的（约 1.83 GB）。告诉 AsrService
    // 别让 Qwen3 加载时把 ASR 踢掉 —— 那是这两页要用的大头，一踢就成乒乓闪退。
    AsrService.enterVoiceUi();
    // 仅生成商店宣传图时（见 promo_shots.dart，release 默认关闭）预置多轮问答。
    if (kPromoShots) _rows.addAll(kPromoFaceRows);
    // 原型 hasUnsaved()：有对话行就算有未保存内容。
    AppNav.registerUnsaved(
      AppRoutes.face,
      () => _rows.isNotEmpty,
      onSave: _saveToHistory,
      // 宿主从 SDK 外面退出时也要收麦、停播报。
      onLeave: _teardown,
    );
    // TTS 会话**不预热**：面对面是双向的，两句话就可能用到两台引擎（中文 Kokoro
    // 实测 +646 MB、其余语种 Supertonic 380 MB），先建哪台都有一半概率白付。
    // 语音页里 ASR 1059 + MT 366 已经 1425，再加一台就贴 XS 的 jetsam 线
    // （12-09 09:29 就是这样被 SIGKILL 的）。首句播报时按语种懒加载，晚 1~3 s。
    // ASR 是进程级共享的（和听译页同一份），这里只负责触发与回灌状态。
    AsrService.instance.addListener(_onAsrChanged);
    // 仅测试用：直接进入「识别中」，跳过需要麦克风插件的 [_beginTurn]。
    // 不启计时器/波形 —— 那会让 widget 测试里的 pumpAndSettle 永远等不到停。
    if (FacePage.debugRecording) _activeSide = FaceTurn.left;
    if (!kPromoShots) {
      unawaited(_warmUpAsr());
    } else {
      AsrService.instance.markReady();
    }
    // 翻译器提前建好（见 [_warmUpTranslate]）。首帧之后：initState 里读不到 AppScope。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_warmUpTranslate());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = AppScope.of(context);
    if (identical(s, _packsRef)) return;
    _packsRef?.removeListener(_onPacksChanged);
    _packsRef = s..addListener(_onPacksChanged);
  }

  /// 翻译器是「首次调用才创建」，构造 + 模型加载要 1~3 秒。面对面还是**双向**的，
  /// 两个方向各有一份 translator，不预热就会连续两次卡在「第一次说话」上。
  ///
  /// 只在语言包已下载时预热，避免替用户偷偷触发下载。
  Future<void> _warmUpTranslate() async {
    final pair = AppScope.of(context).langPair(AppRoutes.face);
    for (final side in const [FaceTurn.left, FaceTurn.right]) {
      final dir = FaceTurn.langs(side, pair);
      try {
        if (!await _mt.isModelDownloaded(dir.to)) continue;
        await _pipeline.translateText('你好', sourceLang: dir.from, targetLang: dir.to);
      } catch (_) {
        // 预热失败不影响功能：真到翻译时还会再试一次。
      }
    }
  }

  void _onAsrChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _warmUpAsr() async {
    final svc = AsrService.instance;
    await svc.warmUp();
    // 成功才解锁：失败时保持锁定，避免每次包状态变化都再撞一次 OOM。
    if (svc.ready) _asrRetryPending = false;
    if (!mounted) return;
    // 只有「缺件」才让资源页退回可下载态：加载异常（图与权重不匹配、OOM）
    // 不代表包坏了，把 961MB 的包退回去逼用户重下是更差的选择。
    if (svc.broken) AppScope.of(context).invalidatePackage('asr');
    setState(() {});
  }

  /// 下载完成后自动补一次 ASR 加载（与听译页同款，理由见那边的注释）。
  ///
  /// 用户停在面对面页时包还没下完 → `_load()` 失败 → 底部一直挂着「资源包
  /// 不完整」；下载几分钟后跑完 100%，但没人再调 `warmUp()`，界面就永久停在
  /// 那个结论上，看起来像「下了也没用」。
  void _onPacksChanged() {
    if (!mounted || _asrRetryPending) return;
    final svc = AsrService.instance;
    if (svc.ready || svc.loading) return;
    if (_packsRef?.status('asr') != PkgStatus.done) return;
    _asrRetryPending = true;
    // 句柄必须留着给 dispose 取消，否则 widget 测试报 pending timer。
    _asrRetryTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) unawaited(_warmUpAsr());
    });
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对。
    unawaited(ScreenAwake.release());
    // 与 initState 的 enterVoiceUi 成对。最后一个语音页走掉时，由 AppState 决定
    // 要不要把 ASR 的 1.05 GB 收回去（只有装载了 Qwen3 才需要）。
    AsrService.exitVoiceUi();
    AppNav.unregisterUnsaved(AppRoutes.face);
    AsrService.instance.removeListener(_onAsrChanged);
    _packsRef?.removeListener(_onPacksChanged);
    _packsRef = null;
    _asrRetryTimer?.cancel();
    _tick?.cancel();
    _hardStop?.cancel();
    _watchdog?.cancel();
    _pcmSub?.cancel();
    _vad?.onSegment = null;
    _scroll.dispose();
    _textScroll.dispose();
    _wave.dispose();
    // 播报中的 TTS 不会自己停：离开页面还在念，用户以为关不掉了。
    unawaited(TtsService.instance.stop());
    _recorder?.dispose();
    super.dispose();
  }

  // ───────────────────────── 录音与一轮对话 ─────────────────────────

  /// 点某一侧的麦克风：立刻开始录这一段（手动模式，不再靠静音自动断句）。
  ///
  /// 与旧版最大的区别：这里不再「点同一边 = 放弃」，也不再在一轮中途换边。
  /// 一段只由底部那颗「点击翻译」结束 —— 录音时两侧卡片已经换成单按钮，
  /// 用户没有第二个可点的入口，所以这里只需要挡住重入。
  Future<void> _onMicTap(String side) async {
    if (_thinking || _activeSide != null) return;
    await _beginTurn(side);
  }

  Future<void> _beginTurn(String side) async {
    // 正在播报上一句：先停，否则这一轮会把译文原样录进去。
    await TtsService.instance.stop();
    if (!mounted) return;

    if (!AsrService.instance.ready) {
      showProtoToast(context, context.t(_asrHintKey));
      unawaited(AsrService.instance.warmUp());
      return;
    }

    final pair = AppScope.of(context).langPair(AppRoutes.face);
    final dir = FaceTurn.langs(side, pair);

    // 缺翻译语言包就别开麦（与听译页同一条）：这一侧说的语言或要译成的语言
    // 没模型时，说完一整句才弹窗 = 那句话白说。提前在点麦克风这一刻拦下。
    if (!await ensureLangPacksReady(
      context,
      src: dir.from,
      tgt: dir.to,
      engine: _mt,
    )) {
      return;
    }
    if (!mounted) return;

    try {
      if (!await _rec.hasPermission().timeout(const Duration(seconds: 3))) {
        if (mounted) showProtoToast(context, context.t('listen.micDenied'));
        return;
      }
      // 运行时权限 granted 但 AppOps 被禁时 AudioRecord 会被系统拒绝，
      // 提前拦下并明确提示权限问题（与听译页一致）。
      if (!await MicPermission.osAllowed()) {
        unawaited(diagLog('face: 开麦被拦 系统录音权限被禁(AppOps)'));
        if (mounted) showProtoToast(context, context.t('listen.micDenied'));
        return;
      }
      // 与听译页同一套参数（见 FaceTurn.hangoverMs 的注释）：一段的边界交给
      // 按钮，VAD 只负责切识别单元，所以不用再等 1.2 秒判句尾。
      final vad = VadSegmenter(
        hangoverMs: FaceTurn.hangoverMs,
        maxSegmentMs: FaceTurn.maxSegmentMs,
        softCutMs: FaceTurn.softCutMs,
      );
      // 切出一句就送识别。onSegment 在 add() 的调用栈里同步触发，只能入队。
      // 面对面页不做切点去重（两边轮流说，两段文本前缀相同就是真的都说了），
      // 所以第二个参数直接丢弃。
      vad.onSegment = (seg, _) => _enqueue(seg);

      final stream = await _rec
          // 面对面必须外放：两个人对着同一台手机，译文要让对面听见。
          // 听译用的那份配置刻意不带 defaultToSpeaker（戴耳机听译文是主场景）。
          .startStream(kFaceRecordConfig)
          .timeout(const Duration(seconds: 5));

      _turnSide = side;
      _turnFrom = dir.from;
      _turnTo = dir.to;

      _vad = vad;
      _micRebuilds = 0;
      _lastRebuildAt = null;
      // 收音统计先清零再挂流：否则第一块 PCM 有可能赶在 setState 之前落地，
      // 把「本轮收到过音频」这件事又抹掉。
      _turnHadAudio = false;
      _pcmChunks = 0;
      _peak = 0;
      _attachStream(stream);
      if (!mounted) return;
      setState(() {
        _activeSide = side;
        _sentences.clear();
        _live = '';
        _queue.clear();
        _recStart = DateTime.now();
        _elapsed = Duration.zero;
        _silenceSince = DateTime.now();
      });
      _startClock();
    } catch (e) {
      // 少数定制 ROM 不提供流式录音。面对面没有「录到文件」的回退路径：
      // 一段只有几秒，回退到文件模式等于每次都要等整段落盘，不如直接报错。
      await _stopMic();
      unawaited(diagLog('face: 开麦失败 $e'));
      final hintKey = await MicPermission.failureKey();
      if (mounted) showProtoToast(context, context.t(hintKey));
    }
  }

  /// 计时 + 两个兜底：一直不开口（10s）、忘了点按钮（5min）。
  void _startClock() {
    // 波形从这里开始动，而不是 initState：没在录音时让它空转既耗电，也会让
    // 测试里的 pumpAndSettle 等不到停。
    if (!_wave.isAnimating) _wave.repeat();
    _tick?.cancel();
    _hardStop?.cancel();
    _tick = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || _activeSide == null) return;
      final start = _recStart;
      if (start != null) {
        setState(() => _elapsed = DateTime.now().difference(start));
      }
      // 一直没开口就收回麦克风；一旦有字或有声就重新计时。
      //
      // 判据里**必须**带上 `_turnHadAudio`：流死掉时 VAD 永远 inSpeech=false、
      // 也永远没有字，看上去和「用户没开口」一模一样。少了这一条，用户对着
      // 一个哑掉的麦克风说十秒，等来的是「没听到声音」—— 结论完全说反了。
      // 那种情况交给 [_startWatchdog] 去重建流。
      final vad = _vad;
      final silent = FaceTurn.noSpeechAt(
        hadAudio: _turnHadAudio,
        inSpeech: vad?.inSpeech ?? false,
        hasText: _sentences.isNotEmpty || _live.isNotEmpty,
      );
      if (!silent) {
        _silenceSince = DateTime.now();
        return;
      }
      final since = _silenceSince;
      if (since != null &&
          DateTime.now().difference(since) >= FaceTurn.silenceTimeout) {
        _logAudioStats('静音超时');
        unawaited(_cancelTurn(noSpeech: true));
      }
    });
    _hardStop = Timer(FaceTurn.hardLimit, () {
      // 忘了点按钮也别一直录：到点按「点击翻译」处理，说过的话不能白说。
      unawaited(_commitTurn());
    });
    _startWatchdog();
  }

  /// 订阅一条 PCM 流。**三个回调都要接。**
  ///
  /// 旧实现只写了 `onError: (_) {}`（听译页当初是同一个坑，已经修过 —— 见
  /// `ListenPage._attachStream` 的注释）。`record` 的流在蓝牙路由切换、来电、
  /// 别的 App 抢麦克风之后会悄悄死掉：**不抛错、不发 done，只是永远不再推
  /// 数据**。界面还在计时、波形还在动，用户完全看不出麦克风已经哑了。
  ///
  /// 所以：`onData` 记「还活着」的时间戳给看门狗用，`onError` / `onDone`
  /// 直接走恢复，而不是装作没看见。
  void _attachStream(Stream<Uint8List> stream) {
    unawaited(_pcmSub?.cancel());
    _pcmSub = null;
    _lastPcmAt = DateTime.now();
    _pcmSub = stream.listen(
      (bytes) {
        final now = DateTime.now();
        _lastPcmAt = now;
        _turnHadAudio = true;
        _pcmChunks++;
        final pcm = pcm16ToFloat32(bytes);
        // 峰值只用来在失败时区分「流活着但全是静音」和「流根本不动」。
        for (final v in pcm) {
          final a = v.abs();
          if (a > _peak) _peak = a;
        }
        // 音频真的回来了：撑过 [MicHealth.forgetAfter] 就把重建次数清零，
        // 否则长会话里零散几次路由抖动会累加满额，变成「终身最多救三次」。
        if (_micHealth.shouldForget(_micRebuilds, _lastRebuildAt, now)) {
          _micRebuilds = 0;
          _lastRebuildAt = null;
        }
        _vad?.add(pcm);
      },
      // 单块解码失败不该终止整段，VAD 会自然地把这段当静音；但整条流报错
      // 或正常结束，说明麦克风已经没了，不能继续假装在收音。
      onError: (Object err) {
        debugPrint('[face] pcm stream error: $err');
        unawaited(_recoverMic('error'));
      },
      onDone: () {
        debugPrint('[face] pcm stream done');
        unawaited(_recoverMic('done'));
      },
      cancelOnError: false,
    );
  }

  /// 丢掉旧流、重新开一条。给恢复路径用（首轮由 [_beginTurn] 直接开）。
  Future<bool> _startFreshStream() async {
    if (_vad == null) return false;
    try {
      final stream = await _rec
          .startStream(kFaceRecordConfig)
          .timeout(const Duration(seconds: 5));
      _attachStream(stream);
      return true;
    } catch (e) {
      debugPrint('[face] startStream failed: $e');
      return false;
    }
  }

  /// 等一小段时间，看这期间有没有新的 PCM 进来。
  ///
  /// `startStream` 返回成功 ≠ 真有音频：流已经死掉时插件不会抛，只是继续沉默。
  /// 只有「时间戳有没有前进」能区分，所以恢复完必须探一下，把结论写进日志 ——
  /// 下次再出现「说起话来没反应」，日志能直接分开「重建失败」和「重建成功但没声音」。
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

  void _startWatchdog() {
    _watchdog?.cancel();
    // 记住「这一跳本该什么时候到」，用来识别主 isolate 被 ASR 解码占住的时段。
    var nextTick = DateTime.now().add(_watchdogTick);
    _watchdog = Timer.periodic(_watchdogTick, (_) {
      final now = DateTime.now();
      final scheduled = nextTick;
      nextTick = now.add(_watchdogTick);
      if (!mounted || _activeSide == null || _micRebuilding) return;
      if (_micHealth.stalled(scheduled, now)) {
        // 这一跳迟到了：刚才在同步解码，根本没在观测，不能据此判死流 ——
        // 否则每条长句都会白重建一次，还顺手丢掉正在说的半句。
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
  /// 三种触发（看门狗发现长时间没数据 / 流报错 / 流正常结束）都走这一条路，
  /// 因为对用户来说没有区别 —— 都是「麦克风不出声了」。
  Future<void> _recoverMic(String reason) async {
    if (!mounted || _activeSide == null || _micRebuilding) return;

    if (!_micHealth.canRebuild(_micRebuilds)) {
      // 连续救不回来：别再假装在录，也别再等 10 秒静音超时。
      debugPrint('[face] mic lost after $_micRebuilds rebuilds ($reason)');
      _logAudioStats('放弃重建');
      // 次数必须清零：这一轮作废后，用户重点一次麦克风要能重新开始自救。
      _micRebuilds = 0;
      _lastRebuildAt = null;
      // 收尾期间挡住看门狗：下面 await 的时间远超它 1 秒的周期。
      _micRebuilding = true;
      try {
        if (_turnHadAudio) {
          // 说过话、中途才哑的：已经识别出的句子仍然有效，按「点击翻译」收尾。
          await _commitTurn();
        } else {
          // 从头到尾一块 PCM 都没收到：麦克风根本没工作。整轮作废，并且要说是
          // 「麦克风断了」而不是「你没说话」。
          await _cancelTurn();
          if (mounted) showProtoToast(context, context.t('listen.micLost'));
        }
      } finally {
        _micRebuilding = false;
      }
      return;
    }

    _micRebuilding = true;
    _micRebuilds++;
    _lastRebuildAt = DateTime.now();
    debugPrint('[face] mic recover #$_micRebuilds ($reason)');
    try {
      unawaited(_pcmSub?.cancel());
      _pcmSub = null;
      // stop 在流已死时可能抛，失败不影响后面的重建。
      try {
        await _rec.stop().timeout(const Duration(milliseconds: 800));
      } catch (_) {}
      if (!await _startFreshStream()) {
        debugPrint('[face] startStream 仍失败，交给下一次看门狗');
        return;
      }
      // 重建期间的静音不该算进「一直没开口」：那段是麦克风坏了，不是用户不说话。
      // 不重置的话，刚救回一条流就可能立刻被 10 秒计时判成没说话。
      _silenceSince = DateTime.now();
      final live = await _probeAudio(const Duration(milliseconds: 800));
      debugPrint('[face] mic recovered #$_micRebuilds live=$live');
      if (live) {
        // 救活了就销账：give-up 要防的是「怎么救都救不回来」，不是「救回来了
        // 但过一会儿又哑」—— 后者是路由切换的正常副作用，累计会变成假死。
        _micRebuilds = 0;
        _lastRebuildAt = null;
      }
    } finally {
      _micRebuilding = false;
    }
  }

  /// 收尾时打一行收音统计。
  ///
  /// 「说了话没识别」有三种完全不同的原因，界面上长得一模一样：麦克风没送数据
  /// （chunks=0）、送到了但全是静音（peak≈0）、有声音但 ASR 没出字（chunks 和
  /// peak 都正常）。不把这几个数打出来，下次只能靠猜。
  void _logAudioStats(String why) {
    debugPrint('[face] 收音统计（$why）：chunks=$_pcmChunks '
        'peak=${_peak.toStringAsFixed(4)} hadAudio=$_turnHadAudio '
        'rebuilds=$_micRebuilds ${_vad?.inSpeech == true ? 'VAD=inSpeech' : 'VAD=silence'}');
  }

  /// VAD 切出一段 → 入队。同步回调，不能在这里 await 识别。
  void _enqueue(Float32List seg) {
    _queue.add(seg);
    unawaited(_drainQueue());
  }

  /// 串行识别：一次只喂一段给 ASR（引擎 _busy 时会直接抛错）。
  Future<void> _drainQueue() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final seg = _queue.removeAt(0);
        if (!mounted) return;
        // 上一段的结果已经并入 _sentences，流式文本要清掉，避免重复显示。
        setState(() => _live = '');
        // 与听译页同一条：音频层只看 pcm，解码前就能判。提前判掉既省一次
        // 2~3 s 的空解码，也避免流式把字打到屏幕上、识别完又整条撤回。
        final audioWhy = AsrGate.instance.rejectAudio(seg);
        if (audioWhy != null) {
          debugPrint('[face] 解码前丢弃 $audioWhy');
          continue;
        }
        var text = '';
        try {
          final r = await AsrService.instance.engine.transcribe(
            seg,
            // 两侧各说各的语言，必须把这侧选定的源语交给 ASR 强制出字：
            // 否则「对方·English」说了句带口音的话，LID 猜成泰语，整行就废了。
            srcLang: _turnFrom,
            onPartial: (partial, _) {
              // 解码 0.28s/token，一句 5s+；边解边上屏，第一个字约 1.5s 可见。
              if (!mounted) return;
              setState(() => _live = partial);
              _followText();
            },
          );
          text = r.text.trim();
        } catch (e) {
          // 单段失败不打断整段：已经识别出的句子仍然有效。
          debugPrint('[face] asr failed: $e');
        }
        if (!mounted) return;
        // 与听译页同一条闸门：非语音段不并入 _sentences，否则整轮翻译会被
        // 带进一个「嗯」，对方听到的译文开头莫名其妙。
        if (text.isNotEmpty) {
          final why = AsrGate.instance.reject(seg, text);
          if (why != null) {
            debugPrint('[face] 丢弃非语音段 $why ← "$text"');
            text = '';
          }
        }
        setState(() {
          _live = '';
          if (text.isNotEmpty) _sentences.add(text);
        });
        _followText();
      }
    } finally {
      _draining = false;
    }
  }

  /// 等识别队列彻底排空（含正在跑的那一段）。
  ///
  /// 收尾时最怕「用户说完就点按钮」：最后半句还在 VAD 缓冲/识别中，不能丢。
  /// 加 30 秒上限是为了防某个 ROM 上 transcribe 卡死不返回，整页跟着挂住。
  Future<void> _waitQueueIdle() async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (mounted && (_queue.isNotEmpty || _draining)) {
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 点「点击翻译」：停麦 → 等末句 → 补尾巴 → 拼接 → 整段翻译 → 上屏。
  Future<void> _commitTurn() async {
    if (_activeSide == null) return;
    final side = _turnSide;
    final from = _turnFrom;
    final to = _turnTo;

    // 1. 先把最后半句切出来：用户说完没停顿就点按钮，这段还压在 VAD 缓冲里。
    _vad?.flush();
    // 2. 停麦。之后不再喂数据，队列里剩下的段由 _drainQueue 继续消化。
    await _stopMic();
    if (!mounted) return;
    final start = _recStart;
    setState(() {
      _activeSide = null;
      _thinking = true;
      if (start != null) _elapsed = DateTime.now().difference(start);
    });

    // 3. 等在跑的那一句和队列全部解完 —— 半句不能说丢就丢。
    await _waitQueueIdle();
    if (!mounted) return;

    final parts = List<String>.from(_sentences);
    final src = FaceTurn.joinSegments(parts);
    if (src.isEmpty) {
      setState(() {
        _thinking = false;
        _sentences.clear();
        _live = '';
      });
      _logAudioStats('一段都没识别出');
      showProtoToast(context, context.t('face.noSpeech'));
      return;
    }

    // 4. 原话先上屏（译文留空占位），别让用户盯着转圈等 MT。
    var index = -1;
    setState(() {
      index = _rows.length;
      _rows.add(FaceTurn.row(side, src, '', to));
      _sentences.clear();
      _live = '';
    });
    _followEnd(force: true);

    // 5. 整段翻。管线 A 有长度上限，一次送几百字可能翻不动，退回按句翻再拼。
    var mt = await _translate(src, from: from, to: to);
    if (mt.isEmpty && parts.length > 1) {
      final outs = <String>[];
      for (final p in parts) {
        final one = await _translate(p, from: from, to: to);
        if (one.isEmpty) break;
        outs.add(one);
      }
      mt = FaceTurn.joinSegments(outs);
    }
    if (!mounted) return;
    // 译文和原文一模一样 = 这句其实没翻（用户在「对方」那侧说了中文，MT 拿着
    // 中文当英文翻，原样吐回来）。照抄一遍会让列表里出现「去压春鸟。/ 去压春鸟。」
    // 这种看着像坏掉的行，不如老老实实标成不可用。
    if (mt.trim() == src.trim()) mt = '';
    final filled = mt.isEmpty ? '—' : mt;
    setState(() {
      _rows[index] = FaceTurn.row(side, src, filled, to);
      _thinking = false;
    });
    if (FaceTurn.shouldAutoSpeak(side)) unawaited(_autoSpeak(filled, to, index));
  }

  /// 单次翻译，失败返回空串（由调用方决定是否按句重试）。
  Future<String> _translate(String src, {required String from, required String to}) async {
    try {
      final t = await _pipeline.translateText(src, sourceLang: from, targetLang: to);
      // 缺语种模型：不再是「—」一条空译文了事，点名缺哪个语言并可直接去下。
      if (t.failure == TranslateFailure.modelMissing) {
        _promptMissingLang(t.missingLang ?? to);
      }
      return t.translation?.trim() ?? '';
    } catch (_) {
      // 无 GMS / 引擎异常：交给上层兜底。
      return '';
    }
  }

  /// 自动播报译文（两侧都播）：**永远外放**，不看耳机。
  ///
  /// 面对面是两个人对着同一台手机，译文就是要让对面听见（和
  /// [kFaceRecordConfig] 的强制外放同一理由）。听译页那套「没接耳机不自动念」
  /// 的耳机门控（[AudioRoute.hasHeadphones]）在这里不适用：那是因为听译麦克风
  /// 常开、外放会被录进下一句；面对面是收麦之后才播，且用户就是把手机摆中间。
  /// 早先照搬了听译的耳机门控，结果没接耳机的用户点完「点击翻译」只有字没有
  /// 声音，以为是播报坏了。
  ///
  /// [tag] 是这条气泡的身份（行下标；[_rows] 只追加不删除，所以稳定）。
  /// 不传的话同屏出现两行一样的译文会一起亮成波形。
  /// 自动播报的失败提示**每个语种只弹一次**（和听译页同一口径）。
  ///
  /// 面对面场景里用户往往是「把手机递给对方」的那一方，屏幕被转过去了，
  /// 不弹提示的话双方都以为「就是没声音」，没人知道该去装发音人。
  final Set<String> _speakWarnedLangs = <String>{};

  Future<void> _autoSpeak(String text, String lang, Object tag) async {
    if (text.isEmpty || text == '—') return;
    if (!mounted) return;
    // 2 种仅文字语种（tl/fa）+ 安卓上的 th/ms 没有合成路径：直接跳过，
    // 不进 TtsService 白等 1~2s。文字已经落在屏幕上，对话成立；
    // 喇叭禁用态在气泡旁标出来。
    if (!canSpeakLang(lang)) {
      unawaited(diagLog('face: 自动播报跳过（$lang 不可播）'));
      return;
    }
    try {
      final r = await TtsService.instance.speak(text, lang: lang, tag: tag);
      unawaited(diagLog('face: 自动播报 $lang -> $r'));
      if (!mounted) return;
      final String? key = switch (r) {
        TtsOutcome.noModel => 'toast.ttsMissing',
        TtsOutcome.noMemory => 'toast.ttsNoMemory',
        TtsOutcome.noVoice => 'toast.ttsNoVoice',
        TtsOutcome.unsupported => 'toast.ttsUnsupported',
        TtsOutcome.failed => 'toast.ttsFail',
        _ => null,
      };
      if (key == null) return;
      final primary = lang.contains('-') ? lang.split('-').first : lang.toLowerCase();
      if (!_speakWarnedLangs.add(primary)) return;
      showProtoToast(context, context.t(key));
    } catch (e) {
      // 播报失败不该影响对话，文字已经在屏幕上了。
      unawaited(diagLog('face: 自动播报异常 $e'));
    }
  }

  Future<void> _stopMic() async {
    _tick?.cancel();
    _tick = null;
    // 停录即停看门狗：流已经不再喂数据，继续盯着只会把「本轮已结束」判成死流。
    _stopWatchdog();
    _lastPcmAt = null;
    // 停录即停波形并回到基准位置，下一轮从头起，不会接着上次的相位。
    _wave.stop();
    _wave.value = 0;
    _hardStop?.cancel();
    _hardStop = null;
    final sub = _pcmSub;
    _pcmSub = null;
    _vad?.onSegment = null;
    await sub?.cancel();
    // 没录过音就不要碰录音器：`AudioRecorder()` 会在没有插件的环境（测试/桌面）
    // 直接卡在通道上，而这里是「离开页面」的必经之路 —— 卡住就等于关不掉页面。
    final rec = _recorder;
    if (rec == null) return;
    try {
      // 同理：少数 ROM 上 stop 可能永远不回包。超时就当停好了，反正接下来要
      // 么开新的一轮（会重建流），要么直接离开页面。
      await rec.stop().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
  }

  /// 放弃这一段（一直没开口 / 离开页面）。
  ///
  /// 只清本地状态，不动已经上屏的对话行：用户可能只是想重新说一遍这一段。
  Future<void> _cancelTurn({bool noSpeech = false}) async {
    if (_activeSide == null) return;
    await _stopMic();
    if (!mounted) return;
    setState(() {
      _activeSide = null;
      _sentences.clear();
      _live = '';
      _queue.clear();
      _elapsed = Duration.zero;
      // 这一轮作废，重建次数跟着清零：下一轮是一次全新的收音，不该继承额度。
      _micRebuilds = 0;
      _lastRebuildAt = null;
    });
    if (noSpeech) showProtoToast(context, context.t('face.noSpeech'));
  }

  /// 有新内容就滚到底（对齐听译页：用户正往上翻时不硬拽）。
  void _followEnd({bool force = false}) {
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
    if (!_scroll.hasClients) return true;
    final p = _scroll.position;
    return p.maxScrollExtent - p.pixels <= 80;
  }

  // ───────────────────────── 历史与离开 ─────────────────────────

  /// 存真实对话到历史：一行一条（含左右侧），记录详情按面对面样式还原。
  Future<void> _saveToHistory() async {
    if (_rows.isEmpty || _saved) return;
    _saved = true;
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.face);
    final zh = AppStrings.of(context).isZh;
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hhmm = '${two(now.hour)}:${two(now.minute)}';
    state.addHistory(HistoryEntry(
      type: '面对面',
      summary: '面对面 · ${FaceTurn.summaryOf(pair, zh: zh)}',
      meta: '${_rows.length} 句 · $hhmm',
      src: _rows.first.src,
      mt: _rows.first.mt,
      key: 'face-${now.millisecondsSinceEpoch}',
      srcLang: pair.$1,
      tgtLang: pair.$2,
      lines: [
        for (final r in _rows)
          HistoryLine(src: r.src, mt: r.mt, right: r.right, mtLang: r.lang),
      ],
      createdAt: now.millisecondsSinceEpoch,
    ));
  }

  /// 收尾：停麦、清当前说话方、停播报。**不做导航**。
  ///
  /// 与 [_leavePage] 分开，是因为宿主从 SDK 外面退出时也要跑这一段，
  /// 但不该动宿主的导航栈（见 `KunjingAiRouter.close()`）。
  Future<void> _teardown() async {
    await _stopMic();
    if (_activeSide != null) _activeSide = null;
    await TtsService.instance.stop();
  }

  /// 离开页面（左上角返回 / 系统返回键）。
  ///
  /// 先收麦、停播报，再走保存确认：确认框盖在页面上时还在收音，用户对着框
  /// 说话会被录进去。用户点「取消」留在页面时停在待机，点一下就能重新开始。
  Future<void> _leavePage() async {
    await _teardown();
    if (!mounted) return;
    await AppNav.back(context, from: AppRoutes.face);
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.face);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
      // 面对面同样 28 种，其中 4 种只出文字不播报。
      languages: Languages.voiceAvailable(),
      textOnlyCodes: Languages.voiceTextOnly,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.face, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    // 查的是「两个引擎的并集」：Qwen3 独有的粤语、柬埔寨语也要能显示名字。
    final l = Languages.byCode(code);
    if (l == null) return context.t('picker.unknown');
    // 随界面语言切换：中文界面 en 显示「英语」，英文界面才显示 English。
    return AppStrings.of(context).isZh ? l.zh : l.en;
  }

  /// 麦克风按钮不可用时的提示：加载中 > 包缺失/损坏。
  String get _asrHintKey {
    final svc = AsrService.instance;
    if (svc.loading) return 'listen.asrLoading';
    if (svc.ready) return 'listen.start';
    return switch (svc.issue) {
      'broken' => 'listen.asrBroken',
      'failed' => 'listen.asrFailed',
      _ => 'listen.asrMissing',
    };
  }

  String get _emptyHint {
    if (_activeSide != null) return context.t('face.listening');
    if (_thinking) return context.t('face.thinking');
    return context.t('face.empty');
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 系统返回键 / 侧滑默认直接 pop，会绕过「保存到历史」确认，麦克风也还开着。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_leavePage());
      },
      child: ProtoBackground(child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea。
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              ProtoTopNav(
                title: context.t('face.title'),
                from: AppRoutes.face,
                showConnBadge: true,
                connected: AppScope.of(context).deviceConnected,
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
                          final pair = AppScope.of(context).langPair(AppRoutes.face);
                          return LangBar(
                            src: _langName(pair.$1),
                            tgt: _langName(pair.$2),
                            swappable: true,
                            onTapSrc: () => _pickLang(true),
                            onTapTgt: () => _pickLang(false),
                            onSwap: () =>
                                AppScope.of(context).swapLangs(AppRoutes.face),
                          );
                        },
                      ),
                      Expanded(child: _body(p: p)),
                      _faceCta(p: p),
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

  bool get _recording => _activeSide != null;

  /// 浮层里显示的整段草稿：已确认的句子 + 正在流式解码的这一句。
  String get _draftText => FaceTurn.joinSegments([..._sentences, _live]);

  /// 浮层正文贴底跟随；用户手动上滑看前文时不把人拽回来。
  void _followText() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_textScroll.hasClients) return;
      final pos = _textScroll.position;
      if (pos.maxScrollExtent - pos.pixels > 24) return;
      if ((pos.maxScrollExtent - pos.pixels).abs() < 2) return;
      _textScroll.jumpTo(pos.maxScrollExtent);
    });
  }

  /// 内容区：对话列表 + 录音时的压暗层与浮层。
  ///
  /// 压暗层同时是**关闭手势**：识别中点框外任意空白（= 压暗区）就收起浮层、
  /// 放弃这一段，给用户一个除「点击翻译」之外的第二条出口 —— 之前只有等
  /// 10 秒不开口自动收回，想反悔得干等。
  ///
  /// 压暗层必须 `HitTestBehavior.opaque`：否则点它会穿透到底下的对话气泡，
  /// 把上一句译文重新念一遍（外放，对面听得见），而用户以为只是点了个空白。
  Widget _body({required Palette p}) {
    return Stack(
      children: [
        _list(p: p),
        if (_recording) ...[
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => unawaited(_dismissByTapOutside()),
              child: ColoredBox(color: p.bg.withValues(alpha: 0.62)),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 12,
            // 浮层自己也吃点击：框内（含可滚动的正文、计时、波形）都不是
            // 「框外」，点它们不能把这一轮关掉。带空 onTap 是给手势竞技场
            // 一个赢家 —— 光靠 opaque 只影响命中测试，不参与竞争。
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: _overlay(p: p),
            ),
          ),
        ],
      ],
    );
  }

  /// 点浮层外面：关掉识别框，这一段不要了。
  ///
  /// 与 [_cancelTurn] 的差别只在反馈：说过话才提示「已取消」。一个字都没出
  /// 就点掉（比如按错了麦克风）是很常见的动作，每次都弹一句反而吵。
  Future<void> _dismissByTapOutside() async {
    if (_activeSide == null) return;
    final hadText = _draftText.isNotEmpty;
    await _cancelTurn();
    if (!hadText || !mounted) return;
    showProtoToast(context, context.t('face.cancelled'));
  }

  /// 录音浮层：起步态只给波纹，出字后换成「小波形 + 计时 + 正文」。
  ///
  /// 正文限高 3 行、内部滚动，浮层本身不随文字增长 —— 否则浮层会越长越高，
  /// 把底部的「点击翻译」顶下去，用户点不到结束。
  Widget _overlay({required Palette p}) {
    final text = _draftText;
    final hasText = text.isNotEmpty;
    final borderOn = KunjingAiTheme.config.value.hairlineBorder;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: p.card,
        border: borderOn ? Border.all(color: p.line) : null,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: hasText ? 20 : 32,
            width: double.infinity,
            child: Stack(
              alignment: Alignment.center,
              children: [
                hasText ? _miniWaves(p: p) : _pulse(p: p),
                Positioned(
                  right: 0,
                  child: Text(
                    FaceTurn.clock(_elapsed),
                    style: TextStyle(fontSize: 12, color: p.t3),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (hasText)
            _draftBody(p: p, text: text)
          else
            Text(
              context.t('face.listening'),
              style: TextStyle(fontSize: 14, height: 1.55, color: p.t3),
            ),
        ],
      ),
    );
  }

  /// 浮层正文：最多 3 行，溢出才挂滚动条。
  ///
  /// 用 TextPainter 预估高度而不是「永远显示滚动条」：一句话也挂一条满高的
  /// 灰条很难看，而内容不溢出时 Flutter 的 Scrollbar 会把 thumb 画满整条。
  Widget _draftBody({required Palette p, required String text}) {
    final style = TextStyle(fontSize: 14, height: 1.55, color: p.t1);
    return LayoutBuilder(
      builder: (context, c) {
        final tp = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: c.maxWidth - 8);
        final overflows = tp.height > 66.5;
        final view = SingleChildScrollView(
          controller: _textScroll,
          padding: const EdgeInsets.only(right: 8),
          child: Text(text, style: style),
        );
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 66),
          child: overflows
              ? Scrollbar(
                  controller: _textScroll,
                  thumbVisibility: true,
                  thickness: 3,
                  radius: const Radius.circular(2),
                  child: view,
                )
              : view,
        );
      },
    );
  }

  /// 录音中一直动的竖柱。每根按相位错开做正弦起伏，峰值等于原型给的基准高度。
  ///
  /// 系数取 `0.70 + 0.30·sin`：**峰值正好回到基准**，谷值约四成。这样既不会
  /// 把浮层撑高（浮层里高度是写死的 32 / 20），又不会整体看着比原型矮一截。
  Widget _bars({
    required List<double> base,
    required Color Function(int i) color,
    double width = 3,
    double gap = 1.5,
  }) {
    return AnimatedBuilder(
      animation: _wave,
      builder: (context, _) {
        final t = _wave.value;
        return Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (var i = 0; i < base.length; i++)
              Container(
                width: width,
                height: base[i] * FaceTurn.barScale(t, i),
                margin: EdgeInsets.symmetric(horizontal: gap),
                decoration: BoxDecoration(
                  color: color(i),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 听着但还没出字：7 根中间高两侧淡的波纹。
  Widget _pulse({required Palette p}) {
    const heights = [6.0, 13.0, 21.0, 30.0, 21.0, 13.0, 6.0];
    const alphas = [0.28, 0.5, 0.75, 1.0, 0.75, 0.5, 0.28];
    return _bars(
      base: heights,
      width: 3.5,
      gap: 2.5,
      color: (i) => p.accent.withValues(alpha: alphas[i]),
    );
  }

  /// 已在出字：5 根等高节奏的竖柱，和原型 .waves 一致。
  Widget _miniWaves({required Palette p}) {
    return _bars(
      base: const [10.0, 18.0, 14.0, 20.0, 10.0],
      color: (_) => p.accent,
    );
  }

  Widget _list({required Palette p}) {
    if (_rows.isEmpty) {
      // 原型 .empty-tip：贴顶 48px，不垂直居中
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 48, 20, 0),
        child: Align(
          alignment: Alignment.topCenter,
          child: Text(
            _emptyHint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: p.t3),
          ),
        ),
      );
    }
    return ListView.separated(
      controller: _scroll,
      itemCount: _rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 18),
      itemBuilder: (_, i) => _faceRow(row: _rows[i], p: p, tag: i),
    );
  }

  Widget _faceRow({
    required ({bool right, String src, String mt, String lang}) row,
    required Palette p,
    required Object tag,
  }) {
    // 气泡外侧的喇叭：产品要求「逐条播报」，播的是**译文**（用户要听的是
    // 对方能懂的那一句）。识别中的临时行没有译文，不给喇叭。
    // 播报语言跟着行走：右侧那行的译文是**我的语言**，统一按目标语播会拿错
    // 音素表（中文配英文音素 = 空，界面报「没有可播报的内容」）。
    // 仅文字语种：喇叭置灰、点了给明确文案；不再是一个点了没反应的亮喇叭。
    final speakable = canSpeakLang(row.lang);
    void speak() => speakText(context, row.mt, lang: row.lang, tag: tag);
    // TtsService 把「合成中」和「出声」拆成两个独立状态：合成要 1~2s，这段
    // 时间只转圈、没声音。两个都得监听 —— 只听 speaking 的话，从点下去到
    // 出声之间有 1~2 秒毫无反馈，用户会以为播报坏了。手动点喇叭走同一套
    // 合成/播报状态，所以必须和听译页一样有转圈态。
    final tts = TtsService.instance;
    return AnimatedBuilder(
      animation: Listenable.merge([tts.speaking, tts.preparing]),
      builder: (context, _) {
        // 与听译页一致：合成中转圈，出声换成波形，两态都禁用点击。
        //
        // 面对面这一屏同样可能出现两行一模一样的译文（「好的」连说两次），
        // 所以按文本匹配只在这里兜底 —— 没有身份标签时文本就是唯一依据。
        final playing = TtsService.matches(tts.speaking.value, text: row.mt, tag: tag);
        final preparing = TtsService.matches(tts.preparing.value, text: row.mt, tag: tag);
        final dot = SpeakCircle(
          size: 36,
          iconSize: 18,
          playing: playing,
          preparing: preparing,
          p: p,
          onTap: row.mt.isEmpty ? null : speak,
          textOnly: !speakable,
        );
        // 播报/合成中整块不可点：和外侧喇叭圆点保持同一套规则，避免念到一半
        // 手指一碰就把这句话从头再念一遍。
        final canTap = row.mt.isNotEmpty && !playing && !preparing;
        return Row(
          mainAxisAlignment: row.right ? MainAxisAlignment.end : MainAxisAlignment.start,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!row.right) ...[dot, const SizedBox(width: 10)],
            Flexible(
              child: GestureDetector(
                // 整块可点：回看/播报时不用去瞄外侧那个 36 的小圆。
                onTap: canTap ? speak : null,
                behavior: HitTestBehavior.opaque,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 320),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: p.card,
                    border: KunjingAiTheme.config.value.hairlineBorder
                        ? Border.all(color: p.line)
                        : null,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(row.src, style: TextStyle(fontSize: 14, height: 1.5, color: p.t1)),
                      const SizedBox(height: 5),
                      Text(
                        row.mt.isEmpty ? '…' : row.mt,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          // 临时行/没译出来：弱化，别让它看着像最终译文。
                          color: row.mt.isEmpty ? p.t3 : p.t2,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (row.right) ...[const SizedBox(width: 10), dot],
          ],
        );
      },
    );
  }

  Widget _faceCta({required Palette p}) {
    // 录音中：两侧卡片换成一颗整宽按钮 —— 这是唯一的结束入口，所以不存在
    // 「点错了边」的问题，也顺手关掉了录音中途换边（换边等于把这段丢掉）。
    if (_recording) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 28, top: 20),
        child: SizedBox(
          height: 52,
          width: double.infinity,
          child: GestureDetector(
            onTap: () => unawaited(_commitTurn()),
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: p.accent,
                // 全圆胶囊（与弹窗按钮同一口径）。
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                context.t('face.tapToEnd'),
                // 底色是 p.accent，前景跟随 onAccent（按对比度自动选黑/白）：
                // awei 明黄底出黑字，默认绿 / VUB 蓝底仍是白字。
                // 不要写死 Colors.white：浅色主色上根本看不清。
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.onAccent,
                ),
              ),
            ),
          ),
        ),
      );
    }
    final pair = AppScope.of(context).langPair(AppRoutes.face);
    return Padding(
      padding: const EdgeInsets.only(bottom: 28, top: 20),
      child: Row(
        children: [
          Expanded(
            // 卡片上只写语种，不写「我 / 对方」：左右位置本身就区分说话方，
            // 前缀只会把长语种名挤到省略号。语种跟着语言对走 —— 用户把目标
            // 语换成日语后还写着 English，会让人以为没生效。
            // 读屏仍保留说话方：否则两个按钮听起来都只叫「中文 / English」。
            child: Semantics(
              button: true,
              label: '${context.t('face.me')} · ${_langName(pair.$1)}',
              excludeSemantics: true,
              child: _micBtn(
                label: _langName(pair.$1),
                side: FaceTurn.left,
                p: p,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Semantics(
              button: true,
              label: '${context.t('face.other')} · ${_langName(pair.$2)}',
              excludeSemantics: true,
              child: _micBtn(
                label: _langName(pair.$2),
                side: FaceTurn.right,
                p: p,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _micBtn({required String label, required String side, required Palette p}) {
    final on = _activeSide == side;
    // 识别中两边都不能点：ASR 会话串行，插进来只会一起卡住。
    final disabled = _thinking && !on;
    // awei 这类无描边卡片风格：两枚大按钮不画 1px 描边（配置只在选用时开，
    // 默认仍与设计基线逐像素一致）。
    final borderOn = KunjingAiTheme.config.value.hairlineBorder;
    return GestureDetector(
      onTap: disabled ? null : () => _onMicTap(side),
      child: Opacity(
        opacity: disabled ? 0.5 : 1,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 10),
          decoration: BoxDecoration(
            color: on ? p.accentSoft : p.card,
            border: borderOn
                ? Border.all(color: on ? p.accentLine : p.line)
                : null,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            children: [
              // 原型 .face-mic：未激活显示 mic-ic（--accent），激活态
              // .on .mic-ic{display:none} + .on .waves{display:flex} → 5 根深灰柱。
              SizedBox(
                height: 24,
                child: on ? _waves(p: p) : ProtoIconWidget('mic', size: 24, color: p.accent),
              ),
              const SizedBox(height: 8),
              // 原型 .face-mic span{color:var(--t2)}：文字始终 t2，不随激活态变红。
              Text(
                label,
                style: TextStyle(fontSize: 11.5, color: p.t2),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 原型 .waves：5 根圆角竖柱，宽 3px、gap 3px、高 10/18/14/20/10、色 currentColor。
  ///
  /// 录音期间一直动：这枚图标是「麦克风真开着」的唯一视觉证据，静止会被
  /// 当成卡死（用户原话：「这个图标为什么不动？」）。
  Widget _waves({required Palette p}) => _bars(
        base: const [10.0, 18.0, 14.0, 20.0, 10.0],
        color: (_) => p.t2,
      );
}
