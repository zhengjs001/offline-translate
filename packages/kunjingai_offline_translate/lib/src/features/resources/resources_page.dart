import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/l10n/app_strings.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/lang_download_hub.dart';
import '../../core/languages.dart';
import '../../core/network_probe.dart';
import '../../engine/model_downloader.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_router.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-resources：ASR/TTS 固定引擎包 + MT 引擎选择，1:1 还原。
/// 一期下载状态机为桩（原型交互），体积取 manifest.totalBytes。
class ResourcesPage extends StatefulWidget {
  /// 测试可注入假引擎；生产不传，走 ML Kit。
  final TranslatorEngine? engine;

  const ResourcesPage({super.key, this.engine});

  @override
  State<ResourcesPage> createState() => _ResourcesPageState();
}

class _ResourcesPageState extends State<ResourcesPage> {
  /// 0 = ML Kit / 1 = Qwen3-0.6B。**真值在 AppState**（持久化 + 路由），
  /// 页面只做映射：原来这里是页面级 `setState`，关页就丢、翻译页也读不到。
  int get _mt => _state.selectedMtEngine.index;

  /// 用户选了 Qwen3 但整包还没下完：下完自动切过去（不用再点一次）。
  bool _pendingMtSwitch = false;
  bool _doneShown = false; // 「全部下载完成」提示只弹一次

  /// 正在做本地完整性校验的包 id / 语种码。1.2 GB 包的 SHA256 要跑几秒，
  /// 期间把按钮锁成「校验中」，避免连点起多个流式扫描。
  final Set<String> _verifyingPkgs = {};
  final Set<String> _verifyingLangs = {};
  final TextEditingController _langSearch = TextEditingController();
  // 显式持有页面 ScrollController：弹窗 pop 动画期间它仍在 widget 树里，
  // ensureVisible 不指定 controller 会滚到弹窗内部而不是资源页（真机实测）。
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _scrollKey = GlobalKey(); // 直接算相对视口偏移，不靠 ensureVisible 猜 Scrollable
  final GlobalKey _mtDetailKey = GlobalKey(); // 原型 scrollToMtDetail 的滚动目标

  /// 缓存 AppState 引用。
  ///
  /// `AppScope.of` 走 `dependOnInheritedWidgetOfExactType`，在 `dispose()` 与
  /// `await` 之后调用都会命中「called after dispose」断言。页面里到处是 async
  /// 回调，统一用缓存值最稳。
  AppState? _appState;
  AppState get _state => _appState ?? AppScope.of(context);

  /// 语种下载协调器。
  ///
  /// **页面不再持有队列**：用户点返回后队列还得继续跑完剩下的语种，所以它
  /// 住在 AppState 里。这里只是个观察者 —— 读状态、订阅事件弹 toast。
  LangDownloadHub? _hubRef;
  LangDownloadHub get _hub => _hubRef ??= _state.ensureLangHub(widget.engine);

  TranslatorEngine? _engineRef;
  TranslatorEngine get _engine =>
      _engineRef ??= widget.engine ?? _state.translatorEngine;

  StreamSubscription<LangDlEvent>? _hubSub;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _appState = AppScope.of(context);
    _bindHubEvents();
  }

  /// 订阅语种下载事件。
  ///
  /// 队列活得比页面长，所以页面不在时发生的事件必须能被安静丢弃 —— 广播流
  /// 天然满足：没有订阅者就没人收。
  bool _hubBound = false;
  void _bindHubEvents() {
    if (_hubBound) return;
    _hubBound = true;
    _hub.setProbeCodes(Languages.available().map((l) => l.code).toList());
    // 必须是 addListener：AppState 也挂在同一个 hub 上推通知栏。早期这里直接
    // 赋值 `onChanged`，把 AppState 那个回调顶掉了，退出页面还置 null ——
    // 语种下载时通知栏就永远停在第一帧，进度条不动。
    _hub.addListener(_repaint);
    _hubSub = _hub.events.listen(_onHubEvent);
  }

  /// 队列状态变了：重绘本页。
  ///
  /// 单独抽成方法是为了能在 dispose 里按同一个 tear-off 反注册
  /// （Dart 里 `o.f == o.f` 成立）。
  void _repaint() {
    if (mounted) setState(() {});
  }

  /// 队列事件 → 提示。页面已经销毁时直接忽略（用户回来会看到真实状态）。
  void _onHubEvent(LangDlEvent e) {
    if (!mounted) return;
    switch (e) {
      case LangDlSucceeded():
        showProtoToast(context, context.t('toast.langAdded'));
      case LangDlFailed(:final outcome):
        showProtoToast(context, context.t(_langFailText(outcome)));
      case LangBatchFinished(:final ok, :final failed, :final aborted):
        // 汇总而不是逐个弹：一屏几十个 toast 等于没提示。
        if (aborted) {
          showProtoToast(context, context.t('res.batchAborted', {'ok': '$ok'}));
        } else if (failed.isEmpty && ok > 0) {
          showProtoToast(context, context.t('res.allDone'));
        } else if (failed.isNotEmpty) {
          showProtoToast(
            context,
            context.t('res.batchSummary', {
              'ok': '$ok',
              'fail': '${failed.length}',
            }),
          );
        }
    }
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

  /// 下载中途失败的 toast：由 AppState 的 failureSeq 驱动，只弹一次。
  ///
  /// `_maybeShowAllDone` 同款 postFrameCallback，避免在 build 期间操作 Overlay。
  int _seenFailureSeq = 0;
  void _maybeShowDownloadFailure() {
    final seq = _state.failureSeq;
    if (seq == _seenFailureSeq) return;
    _seenFailureSeq = seq;
    final code = _state.lastDownloadFailure ?? 'io';
    // 按错误码选文案：断网 / 连不上说「无网络」，校验失败说「文件损坏」，
    // 其余（HTTP / 清单错误）归一到「下载失败 + 可读原因」，不把 'io' 这种
    // 引擎内部码直接甩给用户。
    final key = switch (code) {
      'sha' || 'incomplete' => 'res.verifyDamaged',
      'io' || 'manifest_io' => 'res.noNetwork',
      _ => 'res.downloadFailed',
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showProtoToast(context, context.t(key, {'x': _friendlyFailure(code)}));
    });
  }

  static String _friendlyFailure(String code) => switch (code) {
        'io' || 'manifest_io' => '网络连接中断',
        'sha' => '文件校验失败',
        'incomplete' => '文件不完整',
        'range' => '续传失败',
        'http_404' || 'manifest_http_404' => '资源不存在',
        'http_403' || 'manifest_http_403' => '无权访问资源',
        _ => code.startsWith('http_') || code.startsWith('manifest_')
            ? '服务暂时不可用'
            : '未知错误',
      };

  /// MT 选项 → AppState 的包 id（index 里 qwen 包按档位选变体，UI 侧用 mt1/mt2）。
  /// 引擎选项 → UI 包 id。
  ///
  /// 只有两个选项之后不再需要分支：ML Kit 走逐语种下载（没有整包），
  /// 整包只有 `mt1`（`mt.qwen3-0.6b`）。原来 `i == 0` 映射到不存在的 `mt2`，
  /// 让「ML Kit」那一行顶着一个永远 idle 的幽灵包。
  static String _mtPkgId(int i) => 'mt1';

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
    // 语种列表默认就在首屏（_mt 初值 0），进页面就该知道哪些语种已下载。
    //
    // 早期只在点「一键下载全部」时才探测，结果是**已下载的语种第一次打开
    // 也显示「下载」按钮**，用户以为没下成功、反复点（真机反馈）。
    // 放 postFrame：探测要打平台通道，不占首帧；探完再重绘一次即可。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureLangProbed();
    });
  }

  @override
  void dispose() {
    _stopNetWatch();
    // 只解绑订阅，**不碰队列**：队列挂在 AppState 上，用户点了返回之后还要
    // 继续把剩下的语种下完 —— 这是这个改动最核心的诉求。
    _hubSub?.cancel();
    _hubSub = null;
    // 只摘掉自己这一个监听：hub 上还挂着 AppState 的（推通知栏）。
    // 页面不在时通知栏还得继续走。
    _hubRef?.removeListener(_repaint);
    _langSearch.dispose();
    _scrollController.dispose();
    // 引擎是 AppState 共享的（生产）时绝不能在这里 dispose：页面关了、翻译页
    // 还要用它。只有测试注入的假引擎由页面负责收尾。
    if (widget.engine != null) _engine.dispose();
    super.dispose();
  }

  /// 下载 / 续传 / 暂停 / 取消 MT 包，全部走统一状态（与 asr / tts 同一条链路）。
  ///
  /// 失败要区分原因：机型内存不足 vs 该包还没有配置下载源 —— 后者是当前
  /// ASR / MT 的真实状态（仓库仍是 PENDING_ 占位），提示「源未配置」比
  /// 默默无反应清楚得多。
  Future<void> _startMtDownload(int i) async {
    if (!await _onlineOrWarn()) return;
    if (!mounted) return;
    if (_state.startDownload(_mtPkgId(i))) return;
    final reason = _state.lastDownloadBlock;
    showProtoToast(context, context.t(reason == 'ram' ? 'toast.ramLow' : 'res.noSource'));
  }

  void _pauseMt(int i) => _state.pause(_mtPkgId(i));

  void _resumeMt(int i) {
    if (_state.status(_mtPkgId(i)) != PkgStatus.paused) return;
    _state.resume(_mtPkgId(i));
  }

  void _cancelMt(int i) => _state.cancelDownload(_mtPkgId(i));

  /// 查各语种模型是否已下载（入口：进页面 / 点批量前 / 选中 ML Kit 引擎）。
  ///
  /// 真正的探测逻辑在 `LangDownloadHub` 里：它在页面销毁后仍然有效（队列要
  /// 继续跑），所以不能再由页面持有。
  Future<void> _ensureLangProbed() => _hub.probe();

  /// 单点下载一个语种：入队，由协调器串行消费。
  ///
  /// 页面只做前置检查（设备可用 / 有网 / 弹提示）。队列、串行、重试、进度
  /// 全在 [LangDownloadHub] 里 —— 用户点返回后队列还要继续跑完剩下的语种，
  /// 那是页面活不到的时候。
  Future<void> _startLangDownload(String code) async {
    if (_hub.blockReason != null) {
      // 设备级不可用：点也是白点，直接说清楚。
      showProtoToast(context, context.t(_blockTextKey));
      return;
    }
    if (!await _onlineOrWarn()) return;
    if (!mounted) return;
    _hub.start(code);
  }

  /// 下载失败 → 文案键。每种原因给的动作不一样，不能合并成一句「下载失败」。
  static String _langFailText(ModelDownloadOutcome outcome) => switch (outcome) {
        ModelDownloadOutcome.noTraffic => 'mt.noTraffic',
        ModelDownloadOutcome.stalled => 'mt.stalled',
        ModelDownloadOutcome.timeout => 'mt.slowTimeout',
        ModelDownloadOutcome.noSpace => 'mt.noSpace',
        ModelDownloadOutcome.noGmsHealthy => 'mt.gmsUnhealthy',
        ModelDownloadOutcome.unsupported => 'mt.engineUnavailable',
        ModelDownloadOutcome.success => 'toast.langAdded',
      };

  /// 原型 scrollToMtDetail()：选中 google 引擎后滚动到下方语种下载列表。
  void _scrollToMtDetail() {
    _hub.probe();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final target = _mtDetailKey.currentContext?.findRenderObject() as RenderBox?;
      final viewport = _scrollKey.currentContext?.findRenderObject() as RenderBox?;
      if (target == null || viewport == null) return;
      // 弹窗 pop 动画期间仍在 widget 树里，ensureVisible 会滚错对象；
      // 直接拿目标与视口的屏幕坐标差，加当前 offset 得到绝对滚动位置。
      final delta = target.localToGlobal(Offset.zero).dy - viewport.localToGlobal(Offset.zero).dy;
      final to = (_scrollController.offset + delta)
          .clamp(0.0, _scrollController.position.maxScrollExtent)
          .toDouble();
      _scrollController.animateTo(to, duration: const Duration(milliseconds: 300), curve: Curves.ease);
    });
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

  /// 每项 .= 名称, $2/$3/$4 = 三格 (b,i) meta（对齐原型 .engine .meta 三列 grid）, $5 = 说明。
  // meta / 说明存 i18n key，$1 为产品名（不翻译）。
  static const engines = [
    ('ML Kit Translate', ('mt1.m1b', 'mt1.m1i'), ('mt1.m2b', 'mt1.m2i'), ('mt1.m3b', 'mt1.m3i'), 'mt1.desc'),
    ('Qwen3-0.6B', ('mt2.m1b', 'mt2.m1i'), ('mt2.m2b', 'mt2.m2i'), ('mt2.m3b', 'mt2.m3i'), 'mt2.desc'),
  ];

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
                  _maybeApplyPendingMt();
                  return SingleChildScrollView(
                    key: _scrollKey,
                    controller: _scrollController,
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SecHeader(title: context.t('res.asr'), fixedTag: context.t('res.fixed'), model: 'Qwen3-ASR 0.6B'),
                        _fixedCard(p: p, id: 'asr', runsUiId: 'asr', meta: [
                          ('res.asr.m1', 'res.asr.m1s'), ('res.asr.m2', 'res.asr.m2s'), ('res.asr.m3', 'res.asr.m3s'),
                        ]),
                        // 中文（Kokoro）与 31 语种（Supertonic-3）已合包成一个 `tts.all`：
                        // 一次下载、一张卡、一条进度。路由仍是自动的（中文走 Kokoro、其余
                        // 走 Supertonic，用户不选引擎），所以不该再摆两张卡各下一次。
                        SecHeader(title: context.t('res.tts'), fixedTag: context.t('res.fixed'), model: _kTtsModel),
                        // `runsUiId: 'tts'` —— 这张卡也要过整机内存门槛：
                        // 安卓 < 5 GB（index 的 `tts.all.minDeviceRamMb`）时按钮置灰、
                        // 第三格写「需 5 GB」。不给下 517 MB 的包，比下完发现
                        // 一句都念不出来好。iOS 走系统发音人的语种本来不需要这个包，
                        // 门槛仍按 index 折算（5000 × 0.6 = 3000），不会误伤 4 GB 的 iPhone。
                        _fixedCard(p: p, id: 'tts', runsUiId: 'tts', meta: [
                          ('res.tts.m1', 'res.tts.m1s'), ('res.tts.m2', 'res.tts.m2s'), ('res.tts.m3', 'res.tts.m3s'),
                        ]),
                        // 曾经挂「三选一」小标签（ML Kit / 0.6B / 1.7B）。1.7B 删掉后只剩
                        // 两个、且已有选择器展示当前引擎，标签只会误导，故去掉。
                        SecHeader(title: context.t('res.mt')),
                        _mtSelect(p: p),
                        _mtPackProgress(p: p),
                        const SizedBox(height: 12),
                        _engineCard(p: p),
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
    final needMb = blocked && id == 'tts' ? _state.ramNeedMb(runsUiId!) : 0;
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

  /// ML Kit 语种模型落在 GMS 私有目录，App 没有读权限，无法逐文件算 SHA256。
  /// 本地能做的校验是重新问引擎「模型是否还在」；不在了就退回可下载态。
  Future<void> _verifyLang(String code) async {
    if (!_verifyingLangs.add(code)) return;
    setState(() {});
    try {
      final ok = await _engine.isModelDownloaded(code);
      if (!mounted) return;
      if (ok) {
        showProtoToast(context, context.t('res.verifyOk'));
      } else {
        _hub.markMissing(code);
        showProtoToast(context, context.t('res.verifyMissing'));
      }
    } finally {
      _verifyingLangs.remove(code);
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
    if (status == PkgStatus.downloading || status == PkgStatus.paused) {
      final pct = _state.progress(id).round();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(progress: pct / 100, pctText: '$pct%', sizeText: _sizeText(id)),
          // 上次被强杀 / 崩溃打断：进度不会自己往前，得说清「点了才会继续」。
          // 用户自己按的暂停不出这句 —— 他知道自己在干什么。
          if (status == PkgStatus.paused && _state.interrupted(id))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                context.t('res.interrupted', {'pct': '$pct'}),
                style: TextStyle(fontSize: 11, color: p.t2),
              ),
            ),
          const SizedBox(height: 10),
          Row(children: [
            _Btn(
              label: status == PkgStatus.downloading ? context.t('res.pause') : context.t('res.resume'),
              // 原型 L1927/L1979：暂停态继续按钮为 primary 实心。
              primary: status == PkgStatus.paused,
              p: p,
              onTap: () => status == PkgStatus.downloading ? _state.pause(id) : _state.resume(id),
            ),
            const SizedBox(width: 8),
            _Btn(label: context.t('res.cancel'), primary: false, p: p, onTap: () => _state.cancelDownload(id)),
          ]),
        ],
      );
    }
    // done
    // 原型 L1844-1845 / L1934：按包大小输出占用 MB；接入真实引擎后取实际包体量。
    // 引擎没给数（一期桩 / 测试）时用实测桩值兜底：ASR 1100 MB、中文 TTS 232 MB，
    // 与卡片规格文案保持一致（原型早期估的 512 / 170 已过时）。
    final usedMb = _state.usedMB(id) ??
        switch (id) {
          'asr' => 909,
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

  Widget _mtSelect({required Palette p}) {
    return GestureDetector(
      onTap: () => _showMtPicker(p),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        decoration: BoxDecoration(
          color: p.panel2,
          border: Border.all(color: p.line),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Expanded(child: Text(_state.selectedMtEngine.label, style: TextStyle(fontSize: 14, color: p.t1))),
            ProtoIconWidget('chev', size: 14, color: p.t3),
          ],
        ),
      ),
    );
  }

  /// MT 段落下面常驻的「Qwen3 翻译整包」下载进度。
  ///
  /// 只在**没选中 Qwen3** 时显示：选中它的卡片里本来就有进度条，摆两处是重复。
  ///
  /// 存在的理由：整包 768 MB，选中态要等下载完才变（见 [_maybeApplyPendingMt]），
  /// 中间那段既非选中、也别处看不到进度，用户会以为「点了没反应」；中途改主意
  /// 选回 ML Kit 时它还在——下载归下载，切换的承诺已经撤销，两件事分开显示。
  Widget _mtPackProgress({required Palette p}) {
    if (_mt == 1) return const SizedBox.shrink();
    final st = _state.status('mt1');
    if (st != PkgStatus.downloading && st != PkgStatus.paused) return const SizedBox.shrink();
    final pct = _state.progress('mt1').round();
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      decoration: BoxDecoration(
        color: p.panel2,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(14),
      ),
      child: PkgProgress(
        progress: pct / 100,
        pctText: '$pct%',
        sizeText: context.t(st == PkgStatus.paused ? 'res.mtPackPaused' : 'res.mtPackDl'),
      ),
    );
  }

  /// 原型 L1023-1030 居中 .dlg-mask；L2074-2081 mtStatusHtml 右侧为可点击 .lang-btn；
  /// L2123-2134：点行空白 / 按钮各有独立语义（按钮 e.stopPropagation）。
  void _showMtPicker(Palette p) {
    final navigator = Navigator.of(context);
    showDialog<void>(
      context: context,
      // 遮罩由下方 Widget 自绘，避免双层叠加。
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        color: Colors.transparent,
        child: GestureDetector(
          onTap: () => navigator.pop(),
          behavior: HitTestBehavior.opaque,
          child: Container(
            color: const Color(0x9E000000),
            alignment: Alignment.center,
            padding: const EdgeInsets.all(30),
            child: GestureDetector(
              onTap: () {},
              child: StatefulBuilder(
                // 弹窗是独立路由，页面 setState 不会重建它；包状态由 AppState
                // 推送，必须在这里再挂一层监听，否则「下载中 → 已下载」不会刷新。
                builder: (dlgCtx, setDlgState) => ListenableBuilder(
                  listenable: _state,
                  builder: (_, _) => Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
                    decoration: BoxDecoration(
                      color: p.panel2,
                      border: Border.all(color: p.line),
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(context.t('res.mtPicker'), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: p.t1)),
                        const SizedBox(height: 14),
                        for (var i = 0; i < engines.length; i++) ...[
                          _mtPickerRow(i: i, p: p, navigator: navigator, setDlgState: setDlgState),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 原型 .mt-opt 单行：radio + 名称 + mtStatusHtml 按钮。点行空白=选择引擎。
  Widget _mtPickerRow({
    required int i,
    required Palette p,
    required NavigatorState navigator,
    required StateSetter setDlgState,
  }) {
    final on = i == _mt;
    return GestureDetector(
      // 原型 L2133：点行空白 → chooseMt(id)（选中 + 下载 + 关闭）。
      onTap: () {
        navigator.pop();
        _chooseMt(i);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 4),
        decoration: BoxDecoration(
          border: i == engines.length - 1 ? null : Border(bottom: BorderSide(color: p.line)),
        ),
        child: Row(
          children: [
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: on ? p.accent : p.t3, width: 2),
              ),
              child: on
                  ? Center(child: Container(width: 10, height: 10, decoration: BoxDecoration(shape: BoxShape.circle, color: p.accent)))
                  : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(engines[i].$1, style: TextStyle(fontSize: 14, color: p.t1)),
                  // 机型内存提示（FR-5）：**不置灰、不拦死**，但让用户在点下去
                  // 之前就知道本机多少、门槛多少、不够会怎样。
                  if (_ramHint(i) case final hint?)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        hint,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: _state.canRun('mt1') ? p.t3 : p.accentDeep,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _mtStatusBtn(i: i, p: p, navigator: navigator, setDlgState: setDlgState),
          ],
        ),
      ),
    );
  }

  /// 原型 mtStatusHtml()：google=描边「按语种下载」按钮；done=t('res.installed') 绿字；
  /// downloading=禁用「下载中」按钮；paused=「继续」按钮；idle=primary「下载」按钮+图标。
  Widget _mtStatusBtn({
    required int i,
    required Palette p,
    required NavigatorState navigator,
    required StateSetter setDlgState,
  }) {
    // google（ML Kit）：原型 data-mt-act="langs" → 选中并滚动到语种列表。
    if (i == 0) {
      return _LangBtn(
        btnKey: const ValueKey('mt-lang-btn-langs'),
        label: context.t('res.byLang'),
        p: p,
        onTap: () {
          navigator.pop();
          _chooseMt(0);
        },
      );
    }
    final st = _state.status(_mtPkgId(i));
    switch (st) {
      case PkgStatus.done:
        // 原型 <span class="st" style="color:var(--ok)">已下载</span>：纯绿字，不可点。
        return Text(context.t('res.installed'), style: TextStyle(fontSize: 11, color: p.accent));
      case PkgStatus.downloading:
        // 原型 <button class="lang-btn" disabled>下载中</button>。
        return _LangBtn(btnKey: ValueKey('mt-lang-btn-$i'), label: context.t('res.downloading'), p: p, enabled: false, onTap: () {});
      case PkgStatus.paused:
        // 原型 data-mt-act="resume"：继续下载 + 选中 + 刷新选项，不关弹窗。
        return _LangBtn(
          btnKey: ValueKey('mt-lang-btn-$i'),
          label: context.t('res.resume'),
          p: p,
          onTap: () {
            _resumeMt(i);
            _chooseMt(i);
            setDlgState(() {});
          },
        );
      default:
        // 原型 primary「⬇ 下载」：data-mt-act="download" → chooseMt（选中 + 下载 + 关闭）。
        return _LangBtn(
          btnKey: ValueKey('mt-lang-btn-$i'),
          label: context.t('res.download'),
          icon: 'download',
          primary: true,
          p: p,
          onTap: () {
            navigator.pop();
            _chooseMt(i);
          },
        );
    }
  }

  Future<void> _chooseMt(int i) async {
    if (!mounted) return;
    final want = i == 0 ? MtEngine.mlkit : MtEngine.qwen3;
    // 用户改主意（排队切 Qwen3 后又选回 ML Kit）：撤销「下完自动切换」。
    // **不打断下载、也不弹任何提示** —— 整包进度一直挂在 MT 段落下面
    // （见 [_mtPackProgress]），用户看得见它还在下；想停自己点暂停。
    if (_pendingMtSwitch && want != MtEngine.qwen3) _pendingMtSwitch = false;
    if (want == MtEngine.qwen3) {
      // 闸 1 · 包就绪：整包没下好就切过去，用户会得到一个「已选中但翻不了」的
      // 状态。改成「先排队下载，下完自动生效」，比让他再点一次清楚。
      //
      // 这件事**不用 toast 喊一遍**：toast 只活 1.8 秒，用户改主意之后它还留在
      // 屏幕上说「下完会自动切换」，就成了假话。改成把状态挂在 MT 段落里常驻
      // （[_mtPackProgress]），撤销排队时它自己消失。
      if (_state.status('mt1') != PkgStatus.done) {
        _pendingMtSwitch = true;
        await _startMtDownload(1);
        return;
      }
      // 闸 2 · 机型内存：**不置灰、不拦死**，只把代价讲清楚并要一次确认。
      if (!await _confirmRamIfNeeded()) return;
      if (!mounted) return;
    }
    _pendingMtSwitch = false;
    final outcome = _state.setMtEngine(want);
    _afterSwitch(want, outcome);
    if (i == 0) {
      // TC-RS-07：点整行也要滚到语种列表，不能只切选中态。
      _scrollToMtDetail();
      // 首次引擎不可用（无 GMS）时 _langProbed 一直是 false：用户再选一次
      // ML Kit 就该重试探测，别让状态永远停在「全部待下载」。
      _ensureLangProbed();
      return;
    }
    // 原型 L2108-2111：qwen idle 直接下载，paused 直接继续。
    final st = _state.status(_mtPkgId(i));
    if (st == PkgStatus.idle) {
      _startMtDownload(i);
    } else if (st == PkgStatus.paused) {
      _resumeMt(i);
    }
  }

  /// MB → 「4」（GB 整数）。用户脑子里的内存是 4 GB / 6 GB，不是 3779 MB。
  static String _gb(int mb) => '${(mb / 1024).round()}';

  /// 计算引擎选项行下面那行小字；null = 不显示（ML Kit 行没有内存门槛）。
  ///
  /// 三态见 FR-5：够用 / 不足 / 探测失败。**门槛值一律来自 index**
  /// （`ramNeedMb` 内部按平台折算），不在文案里写死，避免和 `canRun` 打架。
  String? _ramHint(int i) {
    if (i != 1) return null;
    final ram = _state.deviceRamMb;
    if (ram == null) return context.t('mt.ramUnknown');
    final need = _state.ramNeedMb('mt1');
    final ramGb = _gb(ram);
    if (need <= 0 || _state.canRun('mt1')) return context.t('mt.ramOk', {'ram': ramGb});
    return context.t('mt.ramLow', {'ram': ramGb, 'need': _gb(need)});
  }

  /// 内存低于建议值时的一次确认。返回 false = 用户放弃切换。
  Future<bool> _confirmRamIfNeeded() async {
    final ram = _state.deviceRamMb;
    final need = _state.ramNeedMb('mt1');
    if (ram == null || need <= 0 || _state.canRun('mt1')) return true;
    final vars = {'ram': _gb(ram), 'need': _gb(need)};
    final ok = await showGateDialog(
      context,
      icon: 'info',
      title: context.t('mt.ramLow', vars),
      subtitle: context.t('mt.ramConfirm', vars),
      okText: context.t('mt.ramConfirmOk'),
      result: 'ok',
    );
    return ok == 'ok';
  }

  /// 切换成功后的提示：语种被回退过就指名说，否则只说切到了哪个引擎。
  void _afterSwitch(MtEngine want, MtSwitchOutcome outcome) {
    if (!mounted) return;
    final isEn = AppStrings.of(context).isEn;
    if (outcome.dropped.isNotEmpty) {
      final pair = _state.langPair(AppRoutes.text);
      showProtoToast(
        context,
        context.t('mt.langDropped', {
          'engine': want.label,
          'lang': Languages.label(outcome.dropped.first, isEn: isEn),
          'src': Languages.label(pair.$1, isEn: isEn),
          'tgt': Languages.label(pair.$2, isEn: isEn),
        }),
      );
      return;
    }
    if (want == MtEngine.qwen3) {
      // 预热：整包首译要 2~4 秒建会话，等用户点了「翻译」再付这笔钱太晚。
      // 失败不影响选中（真跑不动时翻译会给出明确失败，不是静默空译文）。
      unawaited(_state.qwen3Engine.warmUp());
    }
    showProtoToast(context, context.t('mt.switched', {'engine': want.label}));
  }

  /// 整包下完了 → 自动切到用户之前选的引擎。
  ///
  /// 为什么不在选中的那一刻直接切：整包 768 MB，切过去要等下载完成才能翻译，
  /// 中间那段时间翻译会一直失败。先排队、下完生效，用户不需要再回来点一次。
  void _maybeApplyPendingMt() {
    if (!_pendingMtSwitch) return;
    if (_state.status('mt1') != PkgStatus.done) return;
    _pendingMtSwitch = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final outcome = _state.setMtEngine(MtEngine.qwen3);
      _afterSwitch(MtEngine.qwen3, outcome);
    });
  }

  Widget _mtActions(Palette p, int i) {
    final id = _mtPkgId(i);
    final st = _state.status(id);
    if (st == PkgStatus.idle) {
      return Row(children: [_Btn(label: context.t('res.download'), icon: 'download', primary: true, p: p, onTap: () => _startMtDownload(i))]);
    }
    if (st == PkgStatus.downloading || st == PkgStatus.paused) {
      final pct = _state.progress(id).round();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(progress: pct / 100, pctText: '$pct%', sizeText: _sizeText(id)),
          const SizedBox(height: 10),
          Row(children: [
            _Btn(
              label: st == PkgStatus.downloading ? context.t('res.pause') : context.t('res.resume'),
              primary: st == PkgStatus.paused,
              p: p,
              onTap: () => st == PkgStatus.downloading ? _pauseMt(i) : _resumeMt(i),
            ),
            const SizedBox(width: 8),
            _Btn(label: context.t('res.cancel'), primary: false, p: p, onTap: () => _cancelMt(i)),
          ]),
        ],
      );
    }
    // done：接入真实引擎后占用取包体量真值，未接入（测试 / golden）回落原型示例值。
    final usedMb = _state.usedMB(id);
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
      Text(
        context.t('res.usedMB', {'n': usedMb?.toString() ?? '470'}),
        style: TextStyle(fontSize: 11, color: p.t2),
      ),
      const SizedBox(width: 8),
      _Btn(
        label: context.t('res.remove'),
        primary: false,
        p: p,
        onTap: () {
          _state.removePackage(id);
          showProtoToast(context, context.t('toast.removed', {'x': engines[i].$1}));
        },
      ),
    ]);
  }

  Widget _engineCard({required Palette p}) {
    final e = engines[_mt];
    // 只剩一个整包（mt1）；1.7B 已删除，不再有 mt2 分支。
    final blocked = !_state.canRun('mt1');
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.card,
        // 原型 .engine 默认 border:var(--line)，只有 .on 才用 accent-line。
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: Text(e.$1, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: p.t1))),
            // 原型 L1946：仅 google 引擎显示「按语种下载」角标。
            if (_mt == 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                  border: Border.all(color: p.line2),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(context.t('res.byLang'), style: TextStyle(fontSize: 10, color: p.t2)),
              ),
          ]),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: _metaCell(b: e.$2.$1, i: e.$2.$2, p: p)),
            const SizedBox(width: 8),
            Expanded(child: _metaCell(b: e.$3.$1, i: e.$3.$2, p: p)),
            const SizedBox(width: 8),
            Expanded(
              child: _metaCell(
                b: e.$4.$1,
                // ML Kit 那档不是整包（Google 按语种投递），「需 N GB」对它没有
                // 意义，维持原来的「内存不足」；只有整包才把门槛写出来 ——
                // 只说不足、不说差多少，用户也不知道该换什么机器。
                i: blocked && _mt == 1 ? 'res.needRam' : (blocked ? 'res.notRunnable' : e.$4.$2),
                rawI: blocked && _mt == 1
                    ? context.t('res.needRam', {'need': _gb(_state.ramNeedMb('mt1'))})
                    : null,
                p: p,
              ),
            ),
          ]),
          const SizedBox(height: 12),
          Text(context.t(e.$5), style: TextStyle(fontSize: 11.5, height: 1.6, color: p.t2)),
          const SizedBox(height: 14),
          // 原型 L1951-1967：google 引擎在说明下方整块「离线语种包」；qwen 为整包操作。
          // 滚动锚点必须落在语种列表本身：挂整张详情卡时，卡片顶部在视口内
          // ensureVisible 会判定「已可见」直接返回，实际滚不到语种列表（TC-RS-07）。
          if (_mt == 0) KeyedSubtree(key: _mtDetailKey, child: _langSearchBox(p)) else _mtActions(p, _mt),
          if (_mt == 0) ...[
            const SizedBox(height: 10),
            // 「一键下载全部」按右对齐挂在标题行尾；窄屏自动换行，不挤压标题。
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(context.t('res.langTitle'), style: TextStyle(fontSize: 11, color: p.t3)),
                _batchLangBtn(p),
              ],
            ),
            const SizedBox(height: 10),
            _langChips(p),
          ],
        ],
      ),
    );
  }

  /// 当前搜索过滤后可见的语种（与 [ _langChips ] 用同一套过滤规则）。
  List<Language> _visibleLangs() {
    final filter = _langSearch.text.trim().toLowerCase();
    final all = Languages.available();
    if (filter.isEmpty) return all;
    return all
        .where((l) =>
            l.zh.toLowerCase().contains(filter) ||
            l.en.toLowerCase().contains(filter) ||
            l.code.toLowerCase().contains(filter))
        .toList();
  }

  /// 一键下载多种语言。
  ///
  /// 只能串行：ML Kit 的 `downloadModel` 没有进度回调、也不接受并发批量，
  /// 进度只能按「已完成语种数 / 总数」呈现。串行还有个好处 —— 一次
  /// `noTraffic` 就立刻停，不必在每个语种上各空等一次探测窗口。
  ///
  /// 队列交给 [LangDownloadHub]：用户中途点返回，剩下没下的语种照样会下完。
  Future<void> _downloadAllLangs() async {
    if (_hub.batchRunning) return;
    // 设备级不可用：批量点下去只会让用户看 59 次一样的失败。
    if (_hub.blockReason != null) {
      showProtoToast(context, context.t(_blockTextKey));
      return;
    }
    if (!await _onlineOrWarn()) return;
    if (!mounted) return;
    // 先探一次再算 todo：否则拿到的是「全部 idle」的旧快照，已下载的语种
    // 会被重下一遍。
    await _hub.probe();
    if (!mounted) return;

    final todo = _visibleLangs()
        .where((l) => _hub.stateOf(l.code) == LangDlState.idle)
        .map((l) => l.code)
        .toList();
    if (todo.isEmpty) {
      showProtoToast(context, context.t('res.allInstalled'));
      return;
    }
    unawaited(_hub.startAll(todo));
  }

  Widget _batchLangBtn(Palette p) {
    final running = _hub.batchRunning;
    final label = running
        ? context.t('res.dlAllN', {'i': '${_hub.batchDone}', 'n': '${_hub.batchTotal}'})
        : context.t('res.dlAll');
    return GestureDetector(
      onTap: running ? _hub.stopBatch : _downloadAllLangs,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          border: Border.all(color: p.line2),
          borderRadius: BorderRadius.circular(99),
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: running ? p.t2 : p.accent),
        ),
      ),
    );
  }

  Widget _langSearchBox(Palette p) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: p.t3.withValues(alpha: 0.06),
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(children: [
        ProtoIconWidget('search', size: 16, color: p.t3),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _langSearch,
            onChanged: (_) => setState(() {}),
            style: TextStyle(fontSize: 13, color: p.t1),
            decoration: InputDecoration(
              hintText: context.t('res.searchPh'),
              hintStyle: TextStyle(fontSize: 13, color: p.t3),
              border: InputBorder.none,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 10),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _langChips(Palette p) {
    final matched = _visibleLangs();
    final banner = _hub.blockReason == null ? null : _engineBlockBanner(p);
    if (matched.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(context.t('res.langEmpty'), style: TextStyle(fontSize: 12, color: p.t3)),
      );
    }
    return Column(
      children: [
        ?banner,
        for (final l in matched) _langChip(l, p),
      ],
    );
  }

  /// 设备级不可用的提示文案键。
  String get _blockTextKey => _hub.blockReason == EngineUnavailableReason.noGms
      ? 'res.engineNoGms'
      : 'res.engineGmsBroken';

  /// 设备级不可用的提示条。不做成 toast：toast 一闪而过，用户回头就忘，
  /// 然后继续点那些注定失败的「下载」。
  Widget _engineBlockBanner(Palette p) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: p.accent.withValues(alpha: 0.06),
        border: Border.all(color: p.accent.withValues(alpha: 0.25)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        context.t(_blockTextKey),
        style: TextStyle(fontSize: 11, height: 1.5, color: p.t2),
      ),
    );
  }

  Widget _langChip(Language l, Palette p) {
    final st = _hub.stateOf(l.code);
    // 探测还没落地时不要先画「下载」：已下载的语种会先闪一下绿按钮再跳成
    // 「检查更新」，正是用户报的那个现象。期间锁定成「检测中…」。
    final probing = _hub.probing && st == LangDlState.idle;
    final queued = _hub.isQueued(l.code);
    // 自动重试：队列在 AppState 上，用户切走再回来这行会显示「重试中 2/3」，
    // 而不是一个让人以为没救了、只能自己再点一遍的「下载」。
    final retryAttempt = _hub.retryAttemptOf(l.code);
    final retrying = retryAttempt > 0;
    // 只有真正在跑的那一个显示进度条；排队的、已下载的都不显示，
    // 避免一屏好几根条同时动（那反而看不出谁在下）。
    final activeHere = st == LangDlState.downloading && _hub.active == l.code;
    final statusText = switch (st) {
      LangDlState.done => context.t('res.installed'),
      _ => queued
          ? context.t('res.queued')
          : retrying
              ? context.t('res.retrying', {
                  'i': '$retryAttempt',
                  'n': '${_state.langRetry.maxAttempts}',
                })
              : '',
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: p.t3.withValues(alpha: 0.03),
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(AppStrings.of(context).isEn ? l.en : l.zh, style: TextStyle(fontSize: 13, height: 1.2, color: p.t1)),
              if (activeHere) ...[
                const SizedBox(height: 6),
                _LangDlBar(est: _hub.est, p: p),
              ] else if (statusText.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(statusText, style: TextStyle(fontSize: 10, color: st == LangDlState.done ? p.accent : p.t3)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 10),
        _Btn(
          label: probing
              ? context.t('res.probing')
              : retrying
                  ? context.t('res.retryingShort')
                  : queued
                      ? context.t('res.queued')
                      : st == LangDlState.idle
                          ? context.t('res.download')
                          : st == LangDlState.downloading
                              ? context.t('res.downloading')
                              : context.t(_verifyingLangs.contains(l.code) ? 'res.verifying' : 'res.update'),
          icon: !probing && !queued && !retrying && st == LangDlState.idle ? 'download' : null,
          primary: !probing && !queued && !retrying && st == LangDlState.idle,
          enabled: !probing &&
              !queued &&
              !retrying &&
              st != LangDlState.downloading &&
              !_verifyingLangs.contains(l.code),
          p: p,
          onTap: st == LangDlState.idle
              ? () => _startLangDownload(l.code)
              : () => _verifyLang(l.code),
        ),
      ]),
    );
  }
}

/// 原型 .lang-btn（L436-441）：height34 / padding 0 11 / radius9 / font11 / gap5 / icon13；
/// .primary 为绿底白字透明边，:disabled 为 opacity .5。用于 MT 选择弹窗右侧操作。
class _LangBtn extends StatelessWidget {
  final String label;
  final String? icon;
  final bool primary;
  final bool enabled;
  final Key? btnKey;
  final Palette p;
  final VoidCallback onTap;
  const _LangBtn({
    required this.label,
    this.icon,
    this.primary = false,
    this.enabled = true,
    this.btnKey,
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
          key: btnKey,
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: primary ? p.accent : Tokens.white05,
            border: primary ? null : Border.all(color: p.line),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                ProtoIconWidget(icon!, size: 13, color: Colors.white),
                const SizedBox(width: 5),
              ],
              Text(label, style: TextStyle(fontSize: 11, color: primary ? p.onAccent : p.t2)),
            ],
          ),
        ),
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

/// 语种下载进度条：**A + B 合体**。
///
/// ML Kit 的语种下载没有进度回调，这里两种形态自动切换：
/// - **B（有估算）**：`est` 非空 → 填充条 + 百分比，数据来自整机接收流量增量；
/// - **A（无估算）**：`est` 为 null（取不到流量 / 零增长 / 大包同时在下载）→
///   一个循环流动的段，**不显示百分比**，不编造数字。
///
/// 视觉沿用原型 `.pkg-progress`：3px 高、圆角、accent 填充，只是更细——
/// 语种行本身只有 13px 高的标题，条太粗会顶开行高。
class _LangDlBar extends StatefulWidget {
  /// 0..1；null 表示走不定量形态。
  final ValueNotifier<double?> est;
  final Palette p;

  const _LangDlBar({required this.est, required this.p});

  @override
  State<_LangDlBar> createState() => _LangDlBarState();
}

class _LangDlBarState extends State<_LangDlBar> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void initState() {
    super.initState();
    // 测试环境不开循环动画：`pumpAndSettle` 会等一个永不结束的动画，直接挂死。
    if (!NetworkProbe.isTestOverride) _c.repeat();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p;
    return ValueListenableBuilder<double?>(
      valueListenable: widget.est,
      builder: (context, est, _) {
        final pct = est == null ? null : (est * 100).round();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              pct == null
                  ? '${context.t('res.downloading')}…'
                  : '${context.t('res.downloading')} $pct%',
              style: TextStyle(fontSize: 10, color: p.t3),
            ),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: SizedBox(
                height: 3,
                child: LayoutBuilder(
                  builder: (context, box) {
                    final w = box.maxWidth;
                    return Stack(
                      children: [
                        // 轨道
                        Positioned.fill(
                          child: ColoredBox(color: p.t3.withValues(alpha: 0.12)),
                        ),
                        if (est != null)
                          Positioned(
                            left: 0,
                            top: 0,
                            bottom: 0,
                            width: w * est,
                            child: ColoredBox(color: p.accent),
                          )
                        else
                          AnimatedBuilder(
                            animation: _c,
                            builder: (context, _) {
                              // 测试环境不给动画值，固定停在中段，渲染结果稳定。
                              final t = NetworkProbe.isTestOverride ? 0.35 : _c.value;
                              final seg = w * 0.38;
                              // 段从完全出左边界滑到完全出右边界
                              final left = (w + seg) * t - seg;
                              return Positioned(
                                left: left.clamp(0.0, w),
                                top: 0,
                                bottom: 0,
                                width: seg.clamp(0.0, w).toDouble(),
                                child: ColoredBox(color: p.accent.withValues(alpha: 0.75)),
                              );
                            },
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
