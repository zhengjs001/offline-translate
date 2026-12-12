import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/l10n/app_strings.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/network_probe.dart';
import '../../core/screen_awake.dart';
import '../../engine/model_downloader.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_router.dart';
import 'dl_failure_text.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 资源页：ASR / TTS / MT 三个整包卡片。
/// 2026-12-10 起 MT 只剩 Qwen3-0.6B int4 一个引擎、一个整包，
/// 不再有引擎选择器，也不再有 ML Kit 的「按语种下载」列表。
class ResourcesPage extends StatefulWidget {
  /// 测试可注入假引擎；生产不传，走唯一的 Qwen3。
  final TranslatorEngine? engine;

  const ResourcesPage({super.key, this.engine});

  @override
  State<ResourcesPage> createState() => _ResourcesPageState();
}

class _ResourcesPageState extends State<ResourcesPage> {
  bool _doneShown = false; // 「全部下载完成」提示只弹一次

  /// 正在做本地完整性校验的包 id。542 MB 包的 SHA256 要跑几秒，
  /// 期间把按钮锁成「校验中」，避免连点起多个流式扫描。
  final Set<String> _verifyingPkgs = {};
  // 显式持有页面 ScrollController：弹窗 pop 动画期间它仍在 widget 树里，
  // ensureVisible 不指定 controller 会滚到弹窗内部而不是资源页（真机实测）。
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _scrollKey = GlobalKey(); // 直接算相对视口偏移，不靠 ensureVisible 猜 Scrollable

  /// 缓存 AppState 引用。
  ///
  /// `AppScope.of` 走 `dependOnInheritedWidgetOfExactType`，在 `dispose()` 与
  /// `await` 之后调用都会命中「called after dispose」断言。页面里到处是 async
  /// 回调，统一用缓存值最稳。
  AppState? _appState;
  AppState get _state => _appState ?? AppScope.of(context);

  TranslatorEngine? _engineRef;
  TranslatorEngine get _engine =>
      _engineRef ??= widget.engine ?? _state.translatorEngine;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _appState = AppScope.of(context);
  }

  /// 原型 L1903 fmtMB：≥1024 MB 用 GB（1 位小数），否则整数 MB。
  static String _fmtMB(int mb) => mb >= 1024
      ? '${(mb / 1024).toStringAsFixed(1)} GB'
      : '$mb MB';

  /// 原型 .pkg-meta 左侧「264 MB / 512 MB」。
  String _sizeText(String id) {
    final s = _state.downloadSizeMB(id);
    return '${_fmtMB(s.done)} / ${_fmtMB(s.total)}';
  }

  /// 下载前统一问一次网络：明确无网就直接提示并拦下，不进入下载态。
  ///
  /// 探测不到（非 Android / 测试环境）返回 null，按放行处理——这与设备内存
  /// 探测同一容错原则：不能因为探测失败就把下载锁死。真正的「连着网但下不动」
  /// 由引擎 failed 态兜底（见 [_maybeShowDownloadFailure]）。
  Future<bool> _onlineOrWarn() async {
    if (await NetworkProbe.isOnline() == false) {
      if (mounted) showProtoToast(context, context.t('res.noNetwork'));
      return false;
    }
    // 确认有网才启动观察窗：接下来 30 秒内掉网立刻提示（引擎 failed 太慢
    // 或静默挂起时，这是用户唯一能及时看到的反馈）。
    _startNetWatch();
    return true;
  }

  /// 下载途中掉网的即时提示。
  ///
  /// 不能只靠引擎 failed：HttpClient 的流读取在断网瞬间可能 TCP 静默重传，
  /// 也可能很快 failed 并把 UI 送回 idle，两种情况下都要让用户知道「是网断了」。
  /// 策略：点下载后开一个 30 秒观察窗，每 2 秒探一次网，掉网立刻提示一次；
  /// 网络恢复或窗口结束自动停。观察窗不依赖 downloadInProgress —— 引擎快速
  /// failed 把 UI 送回 idle 时，窗口仍在，提示不会漏掉。
  Timer? _netWatch;
  Timer? _netWatchStop;
  bool _offlineWarned = false;
  void _startNetWatch() {
    // 测试注入了假探测（fake_async 下 periodic Timer 永不 settle），不启动轮询。
    if (NetworkProbe.isTestOverride) return;
    _netWatch?.cancel();
    _netWatchStop?.cancel();
    _offlineWarned = false;
    _netWatch = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (await NetworkProbe.isOnline() != false) {
        _offlineWarned = false; // 网络恢复，允许下次掉网再提示
        return;
      }
      if (_offlineWarned || !mounted) return;
      _offlineWarned = true;
      showProtoToast(context, context.t('res.noNetwork'));
    });
    _netWatchStop = Timer(const Duration(seconds: 30), () {
      _netWatch?.cancel();
      _netWatch = null;
      _netWatchStop = null;
    });
  }

  void _stopNetWatch() {
    _netWatch?.cancel();
    _netWatchStop?.cancel();
    _netWatch = null;
    _netWatchStop = null;
  }

  /// 下载中途归位的 toast：由 AppState 的 failureSeq 驱动，**弹一次即消费**。
  ///
  /// `_maybeShowAllDone` 同款 postFrameCallback，避免在 build 期间操作 Overlay。
  ///
  /// 水位不放在本 State：「已提示过的序号」若是页面字段，每次进页面都从 0 开始，
  /// 而 AppState 的序号只增不减 —— 于是同一次历史失败会被无限重播（22 号文档）。
  /// 现在门闸只有一个：序号非 0 才弹，弹完立刻清零。
  ///
  /// **归因规则（定案，别放宽）**：只有实时探测返回 `false` 才允许说「当前无网络」。
  /// 错误码只能说明「这次请求失败了」，断流可能是服务端掐的、中间设备断的、
  /// 超时的 —— 这些全发生在用户信号满格的时候，指着他说没网是归错因。
  void _maybeShowDownloadFailure() {
    final seq = _state.failureSeq;
    if (seq == 0) return;
    final code = _state.lastDownloadFailure ?? 'internal';
    // 先消费再挂回调：本次 build 之后若有第二次 build（notifyListeners），
    // 序号已是 0，不会重复弹。
    _state.consumeDownloadFailure();

    final networkish = isNetworkishFailure(code);
    if (!networkish) {
      // 非网络类：校验失败要说「文件坏了」，其余说「已暂停，可重试」。
      // 都不能说成网络问题 —— 那会把人引去开关飞行模式，白折腾一趟。
      final key = switch (code) {
        'sha' || 'incomplete' || 'size' => 'res.verifyDamaged',
        _ => 'res.dlPausedOther',
      };
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showProtoToast(context, context.t(key, {'x': dlFailureText(code)}));
      });
      return;
    }
    unawaited(_showNetworkishFailure());
  }

  /// 网络类归位：先探测再说，避免「满格 5G 上说你没网」。
  ///
  /// 探测返回 null（平台没给答案）时按「网络不稳定」处理 —— 那是不会说错的
  /// 说法；只有确凿的 `false` 才升级成「当前无网络」。
  ///
  /// 这里**不再套 postFrameCallback**：本方法已经在一个 await 之后，
  /// 早就离开了 build，直接弹是安全的；多套一层只会让提示晚一帧。
  Future<void> _showNetworkishFailure() async {
    final online = await NetworkProbe.isOnline();
    if (!mounted) return;
    showProtoToast(context, context.t(online == false ? 'res.noNetwork' : 'res.dlPausedNet'));
  }

  /// MB → 「4」（GB 整数）。用户脑子里的内存是 4 GB / 6 GB，不是 3779 MB。
  /// 门槛值一律来自 index（`ramNeedMb` 内部按平台折算），不写死在文案里。
  static String _gb(int mb) => '${(mb / 1024).round()}';

  /// 语音合成只有一个包：中文（Kokoro）与 31 语种（Supertonic-3）已经合包成
  /// [kMultiTtsPkgId]（`tts.all`），一张卡一次下载。路由仍是自动的 —— 中文走
  /// Kokoro、其余走 Supertonic，用户不选引擎。
  /// 中文包沿用旧别名 `tts`，由 index 里 `default: true` 的那条决定是谁 ——
  /// 所以以后换中文引擎时，这里和 UI 都不用改，只翻 index。

  /// 语音合成卡片上显示的引擎名。两个引擎合包后标题右边要同时体现，
  /// 否则用户在「设置 → 播报语种」里选到外语时，会以为要另下什么。
  static const String _kTtsModel = 'Kokoro+Supertonic';

  /// 卡片上显示的模型名（Toast 与体积兜底共用）。
  static String _pkgName(String id) => switch (id) {
        'asr' => 'Qwen3-ASR 0.6B',
        'tts' => _kTtsModel,
        kMultiTtsPkgId => _kTtsModel,
        _ => id,
      };

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮（引用计数，见 ScreenAwake）。
    // 下载时长按盯着进度条，屏幕一息就什么都看不见了。
    unawaited(ScreenAwake.hold());
    // 旧 int8 / int8g 目录是死数据：进页提示一次，由用户决定何时重下 int4。
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeWarnLegacyMt());
  }

  Future<void> _maybeWarnLegacyMt() async {
    final dirs = await _state.legacyMtPackDirs();
    if (dirs.isEmpty || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => ProtoDialog(
        title: context.t('res.legacyMtTitle'),
        okText: context.t('res.legacyMtOk'),
        showCancel: false,
        onOk: () => Navigator.of(context).pop(),
      ),
    );
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对。
    unawaited(ScreenAwake.release());
    _stopNetWatch();
    _scrollController.dispose();
    // 引擎是 AppState 共享的（生产）时绝不能在这里 dispose：页面关了、翻译页
    // 还要用它。只有测试注入的假引擎由页面负责收尾。
    if (widget.engine != null) _engine.dispose();
    super.dispose();
  }

  /// 由拦截弹窗引导进入且全部下载完成时弹提示（TC-RS-12），主动进入不弹（TC-RS-12b）。
  void _maybeShowAllDone() {
    if (_doneShown || !_state.shouldShowAllDone) return;
    _doneShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showAllDoneDialog(context).then((_) {
        if (mounted) _state.clearEnteredResViaGate();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('res.title'), from: AppRoutes.resources),
            Expanded(
              child: AnimatedBuilder(
                animation: _state,
                builder: (context, _) {
                  _maybeShowAllDone();
                  _maybeShowDownloadFailure();
                  return SingleChildScrollView(
                    key: _scrollKey,
                    controller: _scrollController,
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SecHeader(title: context.t('res.asr'), model: 'Qwen3-ASR 0.6B'),
                        _fixedCard(p: p, id: 'asr', runsUiId: 'asr', meta: [
                          ('res.asr.m1', 'res.asr.m1s'), ('res.asr.m2', 'res.asr.m2s'), ('res.asr.m3', 'res.asr.m3s'),
                        ]),
                        // 中文（Kokoro）与 31 语种（Supertonic-3）已合包成一个 `tts.all`：
                        // 一次下载、一张卡、一条进度。路由仍是自动的（中文走 Kokoro、其余
                        // 走 Supertonic，用户不选引擎），所以不该再摆两张卡各下一次。
                        //
                        // Q6（15 号文档）：iOS 第一层 TTS 路由就命中系统发音人，
                        // 这个 517 MB 的神经包在 iOS 上用不上 → 整张卡（含小节标题）不显示。
                        // 安卓照常显示、照常下载。
                        if (!_state.isIOS) ...[
                          SecHeader(title: context.t('res.tts'), model: _kTtsModel),
                          // `runsUiId: 'tts'` —— 这张卡也要过整机内存门槛：
                          // 安卓 < 5 GB（index 的 `tts.all.minDeviceRamMb`）时按钮置灰、
                          // 第三格写「需 5 GB」。不给下 517 MB 的包，比下完发现
                          // 一句都念不出来好。
                          _fixedCard(p: p, id: 'tts', runsUiId: 'tts', meta: [
                            ('res.tts.m1', 'res.tts.m1s'), ('res.tts.m2', 'res.tts.m2s'), ('res.tts.m3', 'res.tts.m3s'),
                          ]),
                        ],
                        // 2026-12-10 起 MT 只剩 Qwen3-0.6B int4 单档：
                        // 不再有引擎选择器，也不再有 ML Kit 按语种下载列表。
                        SecHeader(title: context.t('res.mt'), model: 'Qwen3-0.6B'),
                        _mtCard(p: p),
                        const SizedBox(height: 28),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// [runsUiId] 非空时，第三格那句能力声明（如「可运行」）随机型档位变化：
  /// 真被 `canRun` 拦下就改口成「内存不足」，能算出门槛就写「需 N GB」。
  ///
  /// 为什么必须改：那句「可运行」是 l10n 里的静态文案，与门控无关。低内存机型上
  /// 会出现同一张卡一边写「可运行」、一边点下载弹「设备内存不足」——iOS 3779
  /// 撞安卓口径门槛时就是这么互相打脸（见 `DeviceInfo.canUse` 的平台折算）。
  ///
  /// 为什么还要写出门槛：只说「内存不足」，用户不知道差多少、该换什么机器；
  /// 写「需 5 GB」他至少知道「这台 4 GB 的不行」。值来自 index（`ramNeedMb`
  /// 内部折算平台口径），不在文案里写死 —— 包换版本时数字要跟着变。
  Widget _fixedCard({required Palette p, required String id, required List<(String, String)> meta, String? runsUiId}) {
    final blocked = runsUiId != null && !_state.canRun(runsUiId);
    // 只有 TTS 卡写出门槛数字（13-语音播报方案 §二）：ASR / MT 的文案沿用原型
    // 「内存不足」，改它们的措辞属于另一个需求，混在一次改动里会打乱既有用例。
    final needMb = blocked && id == 'tts' ? _state.ramNeedMb(runsUiId) : 0;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: p.card, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(Tokens.r)),
      child: Column(
        children: [
          // 原型 .card 内的 meta 网格是 margin:12px 0，卡片上内边距之外再加 12。
          const SizedBox(height: 12),
          Row(
            children: [
              for (final m in meta) ...[
                Expanded(
                  child: _metaCell(
                    b: m.$1,
                    i: blocked && m == meta.last
                        ? (needMb > 0 ? 'res.needRam' : 'res.notRunnable')
                        : m.$2,
                    rawI: blocked && m == meta.last && needMb > 0
                        ? context.t('res.needRam', {'need': _gb(needMb)})
                        : null,
                    p: p,
                  ),
                ),
                if (m != meta.last) const SizedBox(width: 8),
              ],
            ],
          ),
          const SizedBox(height: 12),
          _pkgActions(p: p, id: id, blocked: blocked),
        ],
      ),
    );
  }

  Widget _metaCell({required String b, required String i, required Palette p, String? rawI}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        color: p.t3.withValues(alpha: 0.03),
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.t(b), style: TextStyle(fontSize: 13, height: 1.5, fontWeight: FontWeight.w600, color: p.t1), maxLines: 1, overflow: TextOverflow.ellipsis),
          // 原型 meta 格实测高 59（9 内边距 + 13px 标题 + 10px 小字 + 9 内边距）；
          // 行高与间距按下表对齐，避免卡片整体比原型矮 6px。
          const SizedBox(height: 6),
          // 原型 .meta i 是单行；Android 中文字体比浏览器宽，10px 下 7 字会换行。
          // 锁 maxLines:1 并给 9px，保证「小语种补音素表」等长词单行显示。
          Text(rawI ?? context.t(i), style: TextStyle(fontSize: 9, height: 1.5, color: p.t3), maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  /// 点「下载」。机型档位不满足时不进入下载态，直接用原型已有 toast 提示，
  /// 不新增禁用按钮样式（原型没有「设备不支持」这种视觉）。
  Future<void> _startPkg(String id) async {
    if (!await _onlineOrWarn()) return;
    if (!mounted) return;
    // 旧 int8 / int8g 与新的 int4 不共用权重：先把旧目录清掉再下，
    // 否则 1.23 GB 的死数据会一直占着盘（提示里已说明这件事）。
    if (id == 'mt1') {
      final freed = await _state.cleanupLegacyMtPack();
      if (freed > 0 && mounted) {
        showProtoToast(context, context.t('res.legacyCleaned'));
      }
    }
    if (!mounted) return;
    if (_state.startDownload(id)) return;
    final reason = _state.lastDownloadBlock;
    showProtoToast(context, context.t(reason == 'ram' ? 'toast.ramLow' : 'res.noSource'));
  }

  /// TC-RS-09/10/15：「检查更新」= 校验内置 index 指向的本地文件是否齐全 / 损坏，
  /// **不是**拉取远端比对版本（03 §7.5.4）。发现缺失 / 损坏时 AppState 会把包
  /// 退回 idle，用户点一次「下载」即可用断点续传补齐。
  Future<void> _verifyPkg(String id) async {
    if (!_verifyingPkgs.add(id)) return;
    setState(() {});
    try {
      final integrity = await _state.verifyPackage(id);
      if (!mounted) return;
      showProtoToast(context, context.t(switch (integrity) {
        PackageIntegrity.ok => 'res.verifyOk',
        PackageIntegrity.missing => 'res.verifyMissing',
        PackageIntegrity.damaged => 'res.verifyDamaged',
        // 桩模式 / 没有校验信息：维持原型「已是最新版本」提示，不吓唬用户。
        PackageIntegrity.unknown => 'toast.latest',
      }));
    } finally {
      _verifyingPkgs.remove(id);
      if (mounted) setState(() {});
    }
  }

  Widget _pkgActions({required Palette p, required String id, bool blocked = false}) {
    final status = _state.status(id);
    if (status == PkgStatus.idle) {
      return Row(children: [
        _Btn(
          label: context.t('res.download'),
          icon: 'download',
          primary: true,
          enabled: !blocked,
          p: p,
          onTap: () => _startPkg(id),
        ),
      ]);
    }
    // 收尾校验 / 解包阶段：引擎已置 DlState.verifying，字节早已 100%，
    // 但 SHA + .xz 解包最长实测要 2 分钟。原来这 2 分钟显示成
    // 「100% + 暂停/取消」，K80 上被当成「卡在 100%」（12-12 P10）。
    if (status == PkgStatus.verifying) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(
            progress: 1,
            pctText: context.t('res.verifying'),
            sizeText: _sizeText(id),
          ),
          const SizedBox(height: 10),
          // 校验中不许暂停（暂停会打断解包），只留取消给「等不及」的用户。
          Row(children: [
            _Btn(
              label: context.t('res.cancel'),
              primary: false,
              p: p,
              onTap: () => _state.cancelDownload(id),
            ),
          ]),
        ],
      );
    }
    if (status == PkgStatus.downloading || status == PkgStatus.paused) {
      final pct = _state.progress(id).round();
      // 引擎的 DlState.verifying 是**逐文件**瞬态（SHA + rename，毫秒级），
      // 整包收尾（最后一个文件的 SHA + 解包 + 清旧图）期间 state 仍是 downloading、
      // receivedBytes 已经等于 total —— 界面就是「100% + 暂停/取消」。
      // K80 实测这个窗口 30 s ~ 2 min，被用户当成「卡在 100%」（12-12 P10）。
      // 所以这里按「downloading 且 pct>=100」推断收尾，不能只靠引擎状态。
      final tail = status == PkgStatus.downloading && pct >= 100;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(
            progress: pct / 100,
            pctText: tail ? context.t('res.verifying') : '$pct%',
            sizeText: _sizeText(id),
          ),
          // 上次被强杀 / 崩溃 / 网络打断：进度不会自己往前，得说清「点了才会继续」。
          // 用户自己按的暂停不出这句 —— 他知道自己在干什么。
          //
          // 三档文案，按**错误码**分而不是按「失败过」一刀切：
          //   * 网络类归位（io/stall/timeout/manifest_io/bg_channel）→「网络不稳定」；
          //   * 非网络类归位（投递被系统拒、写盘失败、校验失败）→ 说真实原因，
          //     否则用户会去开关飞行模式，白折腾一趟；
          //   * interrupted（上次被杀 / 息屏）→「点继续」。
          if (status == PkgStatus.paused &&
              (_state.failedOnce(id) || _state.interrupted(id)))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _state.failedOnce(id)
                    ? (isNetworkishFailure(_state.lastError(id))
                        ? context.t('res.dlNetFlaky', {'pct': '$pct'})
                        : context.t('res.dlPausedOther', {
                            'x': dlFailureText(_state.lastError(id)),
                          }))
                    : context.t('res.interrupted', {'pct': '$pct'}),
                style: TextStyle(fontSize: 11, color: p.t2),
              ),
            ),
          const SizedBox(height: 10),
          Row(children: [
            // 收尾阶段不提供暂停：此时暂停既不会加快校验，还可能打断解包。
            if (!tail)
              _Btn(
                label: status == PkgStatus.downloading ? context.t('res.pause') : context.t('res.resume'),
                // 原型 L1927/L1979：暂停态继续按钮为 primary 实心。
                primary: status == PkgStatus.paused,
                p: p,
                onTap: () {
                  if (status == PkgStatus.downloading) {
                    _state.pause(id);
                  } else {
                    _state.resume(id);
                    // 点「继续」等于重新开始一轮：把掉网提示的观察窗也重开一次，
                    // 否则用户回来继续下、网络又断，屏幕上一条提示都不会有。
                    _startNetWatch();
                  }
                },
              ),
            if (!tail) const SizedBox(width: 8),
            _Btn(label: context.t('res.cancel'), primary: false, p: p, onTap: () => _state.cancelDownload(id)),
          ]),
        ],
      );
    }
    // done
    // 原型 L1844-1845 / L1934：按包大小输出占用 MB；接入真实引擎后取实际包体量。
    // 引擎没给数（一期桩 / 测试）时用实测桩值兜底：ASR 705 MB、中文 TTS 232 MB，
    // 与卡片规格文案保持一致。ASR 换了 int4（decoder 356 + encoder 195 + embedding 149），
    // 原来估的 909 已过时。
    final usedMb = _state.usedMB(id) ??
        switch (id) {
          'asr' => 705,
          // 合包后的语音合成：一次下载 430 MB（解压后占 459）。
          'tts' => 430,
          kMultiTtsPkgId => 430,
          _ => 0,
        };
    final verifying = _verifyingPkgs.contains(id);
    return Row(children: [
      _Btn(
        label: context.t(verifying ? 'res.verifying' : 'res.update'),
        primary: false,
        enabled: !verifying,
        p: p,
        onTap: () => _verifyPkg(id),
      ),
      const Spacer(),
      Text(context.t('res.usedMB', {'n': '$usedMb'}), style: TextStyle(fontSize: 11, color: p.t2)),
      const SizedBox(width: 8),
      _Btn(
        label: context.t('res.remove'),
        primary: false,
        p: p,
        onTap: () {
          _state.removePackage(id);
          showProtoToast(context, context.t('toast.removed', {'x': _pkgName(id)}));
        },
      ),
    ]);
  }

  /// 唯一翻译引擎：Qwen3-0.6B int4 整包。
  ///
  /// ML Kit 的「按语种下载」与双引擎选择器已删除；这里只展示整包下载卡片，
  /// 大小/内存门槛取自 index（542 MB / ≥3 GB），不在文案里写死。
  Widget _mtCard({required Palette p}) {
    final blocked = !_state.canRun('mt1');
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(Tokens.r),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: _metaCell(b: 'mt2.m1b', i: 'mt2.m1i', p: p)),
            const SizedBox(width: 8),
            Expanded(child: _metaCell(b: 'mt2.m2b', i: 'mt2.m2i', p: p)),
            const SizedBox(width: 8),
            Expanded(
              child: _metaCell(
                b: 'mt2.m3b',
                i: blocked ? 'res.needRam' : 'mt2.m3i',
                rawI: blocked ? context.t('res.needRam', {'need': _gb(_state.ramNeedMb('mt1'))}) : null,
                p: p,
              ),
            ),
          ]),
          const SizedBox(height: 14),
          _pkgActions(p: p, id: 'mt1', blocked: blocked),
        ],
      ),
    );
  }

}

class _Btn extends StatelessWidget {
  final String label;
  final String? icon;
  final bool primary;
  final bool enabled;
  final Palette p;
  final VoidCallback onTap;
  const _Btn({
    required this.label,
    this.icon,
    required this.primary,
    this.enabled = true,
    required this.p,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: GestureDetector(
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: primary ? p.accent : p.t3.withValues(alpha: 0.06),
            border: primary ? null : Border.all(color: p.line),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[ProtoIconWidget(icon!, size: 13, color: primary ? p.onAccent : p.t2), const SizedBox(width: 8)],
              // 原型 .btn 为 letter-spacing:.02em
              Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.24, color: primary ? p.onAccent : p.t1)),
            ],
          ),
        ),
      ),
    );
  }
}
