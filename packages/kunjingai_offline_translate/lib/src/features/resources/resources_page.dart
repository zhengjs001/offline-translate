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

/// 原型 --tile：浅色 #FFFFFF（panel），深色 rgba(255,255,255,.07) 叠在卡片 #2A2B30 上
/// 得到 #393A3F —— 比卡片亮一档，格子与按钮才有层次（之前误用 panel2，与卡片同色）。
Color _tileOf(BuildContext context, Palette p) =>
    Theme.of(context).brightness == Brightness.dark
        ? Color.alphaBlend(const Color(0x12FFFFFF), p.panel2)
        : p.panel;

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
    await showProtoDialog<void>(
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
    return ProtoBackground(child: Scaffold(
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
                        SecHeader(title: context.t('res.asr'), showLine: false),
                        _fixedCard(p: p, id: 'asr', runsUiId: 'asr', meta: [
                          'res.asr.m1', 'res.asr.m2', 'res.asr.m3',
                        ]),
                        // 中文（Kokoro）与 31 语种（Supertonic-3）已合包成一个 `tts.all`：
                        // 一次下载、一张卡、一条进度。路由仍是自动的（中文走 Kokoro、其余
                        // 走 Supertonic，用户不选引擎），所以不该再摆两张卡各下一次。
                        //
                        // Q6（15 号文档）：iOS 第一层 TTS 路由就命中系统发音人，
                        // 这个 517 MB 的神经包在 iOS 上用不上 → 整张卡（含小节标题）不显示。
                        // 安卓照常显示、照常下载。
                        if (!_state.isIOS) ...[
                          SecHeader(title: context.t('res.tts'), showLine: false),
                          // `runsUiId: 'tts'` —— 这张卡也要过整机内存门槛：
                          // 安卓 < 5 GB（index 的 `tts.all.minDeviceRamMb`）时下载按钮置灰。
                          // 不给下 517 MB 的包，比下完发现一句都念不出来好。
                          // 门槛数字不再写在格子里（12-13 改版）。
                          _fixedCard(p: p, id: 'tts', runsUiId: 'tts', meta: [
                            'res.tts.m1', 'res.tts.m2', 'res.tts.m3',
                          ]),
                        ],
                        // 2026-12-10 起 MT 只剩 Qwen3-0.6B int4 单档：
                        // 不再有引擎选择器，也不再有 ML Kit 按语种下载列表。
                        SecHeader(title: context.t('res.mt'), showLine: false),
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
    ));
  }

  /// 2026-12-13 资源页改版：九格只留一行大字（优点词），小字行全部删除。
  /// 原来的「可运行 / 内存不足 / 需 N GB」随机型改口逻辑随之移除 —— 卡片上
  /// 不再写门槛与规格，门槛仍在 `canRun` 里拦着，低内存点下载照样弹提示，
  /// 只是不再占格子。这里 [runsUiId] 只用于给 [_pkgActions] 置灰下载按钮。
  Widget _fixedCard({required Palette p, required String id, required List<String> meta, String? runsUiId}) {
    final blocked = runsUiId != null && !_state.canRun(runsUiId);
    return Container(
      // 原型 .phone #s-resources .card.flat：panel-2 底、无边框、radius 22、padding 16。
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: p.panel2, borderRadius: BorderRadius.circular(22)),
      child: Column(
        children: [
          Row(
            children: [
              for (final m in meta) ...[
                Expanded(child: _metaCell(b: m, p: p)),
                if (m != meta.last) const SizedBox(width: 8),
              ],
            ],
          ),
          const SizedBox(height: 14), // 原型 .pkg margin-top:14
          _pkgActions(p: p, id: id, blocked: blocked),
        ],
      ),
    );
  }

  /// 一个优点格：只有一行大字，居中显示。
  ///
  /// 数值 1:1 对齐原型 `产品需求/doc/资源包管理页-高仿真原型.html` 的 `.cell`：
  /// 固定高 56、水平内距 4、圆角 11、字号 13.5 / w700。
  /// 之前用上下各 12 的 padding 撑高（实测约 53），比原型矮 3px、字在格里偏挤，
  /// 真机与原型对比时能看出来，故改成显式固定高。
  Widget _metaCell({required String b, required Palette p}) {
    return Container(
      // 原型 .phone .pkg-cell：高 54、--tile 底、无边框、radius 13、14/w500/t1/0。
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: _tileOf(context, p),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Text(
        context.t(b),
        style: TextStyle(fontSize: 14, height: 1.4, fontWeight: FontWeight.w500, letterSpacing: 0, color: p.t1),
        textAlign: TextAlign.center,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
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
          proto: true,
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
              proto: true,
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
            // 只有真正在收字节的下载态才显示网速；暂停 / 收尾校验不显示。
            speedText: status == PkgStatus.downloading && !tail
                ? _state.downloadSpeedText(id)
                : null,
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
                proto: true,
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
            _Btn(label: context.t('res.cancel'), primary: false, p: p, proto: true, onTap: () => _state.cancelDownload(id)),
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
    // 按钮行布局（定案）：检查更新贴最左，占用 X MB 与 删除 抱团靠右。
    // 不用 spaceBetween —— 那会把「占用」扔到正中，与原型/真机都不符。
    return Row(
      children: [
        _Btn(
          proto: true,
          label: context.t(verifying ? 'res.verifying' : 'res.update'),
          primary: false,
          enabled: !verifying,
          p: p,
          onTap: () => _verifyPkg(id),
        ),
        const Spacer(),
        // 原型 .used 是 #5f6368，硬编码在深色皮肤下看不见 → 改走次级字色 t2。
        Text(
          context.t('res.usedMB', {'n': '$usedMb'}),
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w400, color: p.t2),
        ),
        const SizedBox(width: 10), // 原型 .actions.installed .used margin-right:10px
        _Btn(
          proto: true,
          label: context.t('res.remove'),
          primary: false,
          p: p,
          onTap: () {
            _state.removePackage(id);
            showProtoToast(context, context.t('toast.removed', {'x': _pkgName(id)}));
          },
        ),
      ],
    );
  }

  /// 唯一翻译引擎：Qwen3-0.6B int4 整包。
  ///
  /// ML Kit 的「按语种下载」与双引擎选择器已删除；这里只展示整包下载卡片，
  /// 大小/内存门槛取自 index（542 MB / ≥3 GB），不在文案里写死。
  Widget _mtCard({required Palette p}) {
    final blocked = !_state.canRun('mt1');
    return Container(
      // 与 [_fixedCard] 同一套原型数值：panel-2 底、无边框、radius 22、padding 16。
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.panel2,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: _metaCell(b: 'mt2.m1b', p: p)),
            const SizedBox(width: 8),
            Expanded(child: _metaCell(b: 'mt2.m2b', p: p)),
            const SizedBox(width: 8),
            Expanded(child: _metaCell(b: 'mt2.m3b', p: p)),
          ]),
          const SizedBox(height: 14), // 原型 .pkg margin-top:14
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

  /// 按原型 `.btn` 的尺寸绘制（padding 6/14、radius 8）。
  ///
  /// 资源页要 1:1 对齐原型 `产品需求/doc/资源包管理页-高仿真原型.html`，但 [_Btn]
  /// 是资源页内的通用按钮，其它调用点不多；做成开关便于只在本页对齐原型，
  /// 不影响后续别处复用时的默认视觉。
  final bool proto;
  const _Btn({
    required this.label,
    this.icon,
    required this.primary,
    this.enabled = true,
    required this.p,
    required this.onTap,
    this.proto = false,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: GestureDetector(
        onTap: enabled ? onTap : null,
        child: Container(
          padding: proto
              ? const EdgeInsets.symmetric(horizontal: 16, vertical: 9)
              : const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            // 原型 .phone #s-resources .pkg-actions .btn.ghost：--tile 底、无边框、全圆胶囊。
            // 非 proto 分支保留客户皮肤兼容（panel2 + line 描边）。
            color: primary
                ? p.accent
                : (proto ? _tileOf(context, p) : p.t3.withValues(alpha: 0.06)),
            border: primary || proto ? null : Border.all(color: p.line),
            borderRadius: BorderRadius.circular(proto ? 999 : 10),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[ProtoIconWidget(icon!, size: 13, color: primary ? p.onAccent : p.t2), const SizedBox(width: 8)],
              // 12-25 原型 .phone .btn.sm：14/w600/t1（主按钮 onAccent）、无字距。
              Text(
                label,
                style: TextStyle(
                  fontSize: proto ? 14 : 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: proto ? 0 : 0.24,
                  color: primary ? p.onAccent : p.t1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
