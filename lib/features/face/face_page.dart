import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:record/record.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/promo_shots.dart';
import '../../core/rec_config.dart';
import '../../core/speak_action.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/asr/asr_service.dart';
import '../../engine/asr/vad.dart';
import '../../core/languages.dart';
import '../../engine/mlkit_engine.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_service.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import 'face_turn.dart';

/// 高保真原型 s-face：双向语种栏 + 双列对话气泡 + 左右双麦克风，1:1 还原。
///
/// 管线：点一侧麦克风 → 录这一侧说的话 → VAD 判定「说完了」（停顿 1.2s）→
/// 收麦 → Qwen3-ASR 识别 → 管线 A 翻译 → 上屏 → **接了耳机时**自动用对方的
/// 语言念出来。
///
/// 为什么收麦之后才播报：手机麦克风就在扬声器旁边，边播边录会把译文原封不动
/// 录进下一轮，变成「自己念给自己听」。所以「说」和「播」必须严格错开 ——
/// 一轮结束才播，播报期间不收音。
class FacePage extends StatefulWidget {
  const FacePage({super.key});

  @override
  State<FacePage> createState() => _FacePageState();
}

class _FacePageState extends State<FacePage> {
  /// 一行 = 一轮对话。`src` 是说话方原话，`mt` 是译成的对方语言，`lang` 是
  /// `mt` 的语言（左侧行是目标语、右侧行是源语，播报时不能混）。
  final List<({bool right, String src, String mt, String lang})> _rows = [];

  /// 正在收音的一侧（left / right）；null 表示没在录。
  String? _activeSide;

  /// 识别中的中间结果，显示成最后一条临时行。
  String? _partial;
  String? _partialSide;

  /// 识别 + 翻译进行中。这期间不许开新的一轮：ASR 会话是串行的，
  /// 硬插进来只会两边一起卡。
  bool _thinking = false;

  /// 已存过就不再重复写一条（页面可能还在栈里，第二次离开会再触发保存）。
  bool _saved = false;

  VadSegmenter? _vad;
  StreamSubscription<Uint8List>? _pcmSub;

  // 录音器延迟创建：进页面就 new 会在没有插件的环境（桌面/测试）抛
  // MissingPluginException，用户也可能只是进来看一眼。
  AudioRecorder? _recorder;
  AudioRecorder get _rec => _recorder ??= AudioRecorder();

  final TranslatorEngine _mt = MlkitTranslatorEngine();
  late final PipelineA _pipeline = PipelineA(_mt);

  /// 没出声的兜底计时器。
  Timer? _watchdog;
  DateTime? _turnStart;
  DateTime? _lastVoiceSeen;

  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // 仅生成商店宣传图时（见 promo_shots.dart，release 默认关闭）预置多轮问答。
    if (kPromoShots) _rows.addAll(kPromoFaceRows);
    // 原型 hasUnsaved()：有对话行就算有未保存内容。
    AppNav.registerUnsaved(
      AppRoutes.face,
      () => _rows.isNotEmpty,
      onSave: _saveToHistory,
    );
    // 325MB 的 TTS 会话建起来要 1~3s，进页面就预热，别等要播报才转。
    TtsService.instance.warmUp();
    // ASR 是进程级共享的（和听译页同一份），这里只负责触发与回灌状态。
    AsrService.instance.addListener(_onAsrChanged);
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
    if (!mounted) return;
    // 只有「缺件」才让资源页退回可下载态：加载异常（图与权重不匹配、OOM）
    // 不代表包坏了，把 961MB 的包退回去逼用户重下是更差的选择。
    if (svc.broken) AppScope.of(context).invalidatePackage('asr');
    setState(() {});
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.face);
    AsrService.instance.removeListener(_onAsrChanged);
    _watchdog?.cancel();
    _pcmSub?.cancel();
    _vad?.onSegment = null;
    _scroll.dispose();
    // 播报中的 TTS 不会自己停：离开页面还在念，用户以为关不掉了。
    unawaited(TtsService.instance.stop());
    _recorder?.dispose();
    super.dispose();
  }

  // ───────────────────────── 录音与一轮对话 ─────────────────────────

  /// 点某一侧的麦克风：开始说；再点同一边 = 放弃这一轮。
  Future<void> _onMicTap(String side) async {
    if (_activeSide == side) {
      await _cancelTurn();
      return;
    }
    if (_thinking) return; // 上一轮还在识别，等它出结果
    // 换边说：先把当前这一轮收掉（不识别，直接丢），再开新的。
    if (_activeSide != null) await _stopMic();
    await _startTurn(side);
  }

  Future<void> _startTurn(String side) async {
    // 正在播报上一句：先停，否则这一轮会把译文原样录进去。
    await TtsService.instance.stop();
    if (!mounted) return;

    if (!AsrService.instance.ready) {
      showProtoToast(context, context.t(_asrHintKey));
      unawaited(AsrService.instance.warmUp());
      return;
    }

    try {
      if (!await _rec.hasPermission().timeout(const Duration(seconds: 3))) {
        if (mounted) showProtoToast(context, context.t('listen.micDenied'));
        return;
      }
      final vad = VadSegmenter(
        hangoverMs: FaceTurn.hangoverMs,
        maxSegmentMs: FaceTurn.maxSegmentMs,
      );
      // VAD 判定「这一轮说完了」→ 立刻收麦再识别（说/播必须错开）。
      vad.onSegment = (seg) => unawaited(_finishTurn(side, seg));

      final stream = await _rec.startStream(kSpeechRecordConfig).timeout(const Duration(seconds: 5));
      _vad = vad;
      _pcmSub = stream.listen(
        (bytes) => vad.add(pcm16ToFloat32(bytes)),
        // 单块解码失败不该终止整轮，VAD 会自然地把这段当静音。
        onError: (_) {},
        cancelOnError: false,
      );
      if (!mounted) return;
      setState(() {
        _activeSide = side;
        _partial = null;
        _partialSide = null;
      });
      _armWatchdog();
    } catch (_) {
      // 少数定制 ROM 不提供流式录音。面对面没有「录到文件」的回退路径：
      // 一轮只有几秒，回退到文件模式等于每次都要等整段落盘，不如直接报错。
      await _stopMic();
      if (mounted) showProtoToast(context, context.t('listen.recFailed'));
    }
  }

  /// 这一轮说完了：收麦 → 识别 → 翻译 → 上屏 →（有耳机时）播报。
  Future<void> _finishTurn(String side, Float32List seg) async {
    if (_activeSide != side) return; // 已被取消或换边
    await _stopMic();
    if (!mounted) return;
    setState(() {
      _activeSide = null;
      _thinking = true;
      _partialSide = side;
      _partial = '';
    });

    final pair = AppScope.of(context).langPair(AppRoutes.face);
    final dir = FaceTurn.langs(side, pair);
    var src = '';
    try {
      final r = await AsrService.instance.engine.transcribe(
        seg,
        // 两侧各说各的语言，必须把这侧选定的源语交给 ASR 强制出字：
        // 否则「对方·English」说了句带口音的话，LID 猜成泰语，整行就废了。
        srcLang: dir.from,
        onPartial: (text, _) {
          // 解码 0.28s/token，一句话 5s+；边解边上屏，第一个字约 1.5s 可见。
          if (!mounted) return;
          setState(() => _partial = text);
        },
      );
      src = r.text;
    } catch (_) {
      src = '';
    }
    if (!mounted) return;
    if (src.isEmpty) {
      setState(() {
        _thinking = false;
        _partial = null;
        _partialSide = null;
      });
      return;
    }

    // 原话先上屏（译文留空占位），别让用户盯着转圈等 MT。
    var index = -1;
    setState(() {
      index = _rows.length;
      _rows.add(FaceTurn.row(side, src, '', dir.to));
      _partial = null;
      _partialSide = null;
    });
    _followEnd(force: true);

    var mt = '';
    try {
      final t = await _pipeline.translateText(
        src,
        sourceLang: dir.from,
        targetLang: dir.to,
      );
      mt = t.translation ?? '';
    } catch (_) {
      // 无 GMS / 语种模型缺失：保留原文，译文标成不可用。
    }
    if (!mounted) return;
    // 译文和原文一模一样 = 这句其实没翻（用户在「对方」那侧说了中文，MT 拿着
    // 中文当英文翻，原样吐回来）。照抄一遍会让列表里出现「去压春鸟。/ 去压春鸟。」
    // 这种看着像坏掉的行，不如老老实实标成不可用。
    if (mt.trim() == src.trim()) mt = '';
    final filled = mt.isEmpty ? '—' : mt;
    setState(() {
      _rows[index] = FaceTurn.row(side, src, filled, dir.to);
      _thinking = false;
    });
    // 两侧都念（见 FaceTurn.shouldAutoSpeak）：我方说的话译成对方语言要念出来，
    // 对方说的话译回来也要念 —— 只播一半会让人以为播报坏了。
    if (FaceTurn.shouldAutoSpeak(side)) unawaited(_autoSpeak(filled, dir.to));
  }

  /// 自动播报译文（两侧都播，但必须接了耳机 / 外设）。
  ///
  /// **必须接外设才念**：外放的声音会被同一台手机的麦克风收进去，下一轮就变成
  /// 「自己念给自己听」。没接耳机时只上屏，用户要看/要点喇叭都行。
  Future<void> _autoSpeak(String text, String lang) async {
    if (text.isEmpty || text == '—') return;
    if (!mounted) return;
    final st = AppScope.of(context);
    // 蓝牙状态只覆盖经典蓝牙，有线 / USB-C 耳机要问系统当前输出路由，
    // 否则「接了耳机还是不念」。
    if (!st.deviceConnected && !await st.bt.hasExternalAudio()) return;
    if (!mounted) return;
    try {
      await TtsService.instance.speak(text, lang: lang);
    } catch (_) {
      // 播报失败不该影响对话，文字已经在屏幕上了。
    }
  }

  Future<void> _stopMic() async {
    _watchdog?.cancel();
    _watchdog = null;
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

  /// 放弃这一轮（再点一下麦克风 / 一直没出声）。
  Future<void> _cancelTurn({bool noSpeech = false}) async {
    if (_activeSide == null) return;
    await _stopMic();
    if (!mounted) return;
    setState(() {
      _activeSide = null;
      _partial = null;
      _partialSide = null;
    });
    if (noSpeech) showProtoToast(context, context.t('face.noSpeech'));
  }

  /// 兜底：点了麦克风却一直没出声就自动收回。
  void _armWatchdog() {
    _watchdog?.cancel();
    _turnStart = DateTime.now();
    _lastVoiceSeen = null;
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      final vad = _vad;
      if (!mounted || _activeSide == null || vad == null) return;
      if (vad.inSpeech) {
        _lastVoiceSeen = DateTime.now();
        return;
      }
      final since = DateTime.now().difference(_lastVoiceSeen ?? _turnStart!);
      if (since >= FaceTurn.silenceTimeout) {
        unawaited(_cancelTurn(noSpeech: true));
      }
    });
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
    final isEn = AppStrings.of(context).isEn;
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hhmm = '${two(now.hour)}:${two(now.minute)}';
    state.addHistory(HistoryEntry(
      type: '面对面',
      summary: '面对面 · ${FaceTurn.summaryOf(pair, isEn: isEn)}',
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
    ));
  }

  /// 离开页面（左上角返回 / 系统返回键）。
  ///
  /// 先收麦、停播报，再走保存确认：确认框盖在页面上时还在收音，用户对着框
  /// 说话会被录进去。用户点「取消」留在页面时停在待机，点一下就能重新开始。
  Future<void> _leavePage() async {
    await _stopMic();
    if (_activeSide != null) _activeSide = null;
    await TtsService.instance.stop();
    if (!mounted) return;
    await AppNav.go(context, AppRoutes.home, replacement: true);
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.face);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.face, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
  }

  /// 麦克风按钮不可用时的提示：加载中 > 包缺失/损坏。
  String get _asrHintKey {
    final svc = AsrService.instance;
    if (svc.loading) return 'listen.asrLoading';
    if (svc.ready) return 'listen.start';
    return svc.broken ? 'listen.asrBroken' : 'listen.asrMissing';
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
      child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea。
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              ProtoTopNav(
                title: context.t('face.title'),
                routeName: AppRoutes.home,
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
                            onSwap: () {
                              final s = AppScope.of(context);
                              final cur = s.langPair(AppRoutes.face);
                              s.setLang(AppRoutes.face, src: cur.$2, tgt: cur.$1);
                            },
                          );
                        },
                      ),
                      Expanded(child: _list(p: p)),
                      _faceCta(p: p),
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

  Widget _list({required Palette p}) {
    final showPartial = _partial != null && _partialSide != null;
    if (_rows.isEmpty && !showPartial) {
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
    final total = _rows.length + (showPartial ? 1 : 0);
    return ListView.separated(
      controller: _scroll,
      itemCount: total,
      separatorBuilder: (_, _) => const SizedBox(height: 18),
      itemBuilder: (_, i) {
        if (i >= _rows.length) {
          // 识别中的临时行：只有原话，译文留空。
          return _faceRow(
            row: (
              right: FaceTurn.isRight(_partialSide!),
              src: _partial!,
              mt: '',
              // 还没有译文：占位用空串（mt 为空时不挂喇叭，用不到这个值）。
              lang: '',
            ),
            p: p,
            live: true,
          );
        }
        return _faceRow(row: _rows[i], p: p);
      },
    );
  }

  Widget _faceRow({
    required ({bool right, String src, String mt, String lang}) row,
    required Palette p,
    bool live = false,
  }) {
    // 气泡外侧的喇叭：产品要求「逐条播报」，播的是**译文**（用户要听的是
    // 对方能懂的那一句）。识别中的临时行没有译文，不给喇叭。
    // 播报语言跟着行走：右侧那行的译文是**我的语言**，统一按目标语播会拿错
    // 音素表（中文配英文音素 = 空，界面报「没有可播报的内容」）。
    void speak() => speakText(context, row.mt, lang: row.lang);
    return ValueListenableBuilder<String?>(
      valueListenable: TtsService.instance.speaking,
      builder: (context, speakingText, _) {
        // 与听译页一致：播报中换成波形并禁用点击。
        final playing = row.mt.isNotEmpty && speakingText == row.mt;
        final dot = SpeakCircle(
          size: 36,
          iconSize: 18,
          playing: playing,
          p: p,
          onTap: row.mt.isEmpty ? null : speak,
        );
        // 播报中整块不可点：和外侧喇叭圆点保持同一套规则，避免念到一半
        // 手指一碰就把这句话从头再念一遍。
        final canTap = row.mt.isNotEmpty && !playing;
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
                    border: Border.all(color: p.line),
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
    final pair = AppScope.of(context).langPair(AppRoutes.face);
    return Padding(
      padding: const EdgeInsets.only(bottom: 28, top: 20),
      child: Row(
        children: [
          Expanded(
            child: _micBtn(
              // 按钮上写「我 · 中文」，跟着语言对走 —— 用户把目标语换成日语后
              // 还写着 English，会让人以为没生效。
              label: '${context.t('face.me')} · ${_langName(pair.$1)}',
              side: FaceTurn.left,
              p: p,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: _micBtn(
              label: '${context.t('face.other')} · ${_langName(pair.$2)}',
              side: FaceTurn.right,
              p: p,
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
    return GestureDetector(
      onTap: disabled ? null : () => _onMicTap(side),
      child: Opacity(
        opacity: disabled ? 0.5 : 1,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 10),
          decoration: BoxDecoration(
            color: on ? p.accentSoft : p.card,
            border: Border.all(color: on ? p.accentLine : p.line),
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
  Widget _waves({required Palette p}) {
    const List<double> heights = [10, 18, 14, 20, 10];
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (final h in heights)
          Container(
            width: 3,
            height: h,
            margin: const EdgeInsets.symmetric(horizontal: 1.5),
            decoration: BoxDecoration(color: p.t2, borderRadius: BorderRadius.circular(2)),
          ),
      ],
    );
  }
}
