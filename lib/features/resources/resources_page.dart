import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/l10n/app_strings.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../engine/mlkit_engine.dart';
import '../../engine/translator_engine.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-resources：ASR/TTS 固定引擎包 + MT 三选一，1:1 还原。
/// 一期下载状态机为桩（原型交互），体积取 manifest.totalBytes。
class ResourcesPage extends StatefulWidget {
  const ResourcesPage({super.key});

  @override
  State<ResourcesPage> createState() => _ResourcesPageState();
}

class _ResourcesPageState extends State<ResourcesPage> {
  int _mt = 0; // 0 ML Kit / 1 Qwen3-0.6B / 2 Qwen3-1.7B
  bool _doneShown = false; // 「全部下载完成」提示只弹一次

  // MT qwen 包与 google 语种包的本地下载状态机（原型 pkgs.mt2/mt3、langState）。
  final Map<int, PkgStatus> _mtStatus = {1: PkgStatus.idle, 2: PkgStatus.idle};
  final Map<int, double> _mtProgress = {1: 0, 2: 0};
  final Map<String, PkgStatus> _langStatus = {};
  final TextEditingController _langSearch = TextEditingController();
  final GlobalKey _mtDetailKey = GlobalKey(); // 原型 scrollToMtDetail 的滚动目标
  Timer? _mtTicker;

  /// W8：语种包状态改为问引擎（ML Kit 每语种一个模型），不再 1.5s 假装完成。
  final TranslatorEngine _engine = MlkitTranslatorEngine();
  bool _langProbed = false;

  AppState get _state => AppScope.of(context);

  @override
  void dispose() {
    _mtTicker?.cancel();
    _langSearch.dispose();
    _engine.dispose();
    super.dispose();
  }

  void _ensureMtTicker() {
    if (_mtTicker != null) return;
    _mtTicker = Timer.periodic(const Duration(milliseconds: 350), (_) {
      var any = false;
      for (final i in _mtStatus.keys.toList()) {
        if (_mtStatus[i] != PkgStatus.downloading) continue;
        any = true;
        final next = (_mtProgress[i] ?? 0) + 7;
        if (next >= 100) {
          _mtStatus[i] = PkgStatus.done;
          _mtProgress[i] = 100;
        } else {
          _mtProgress[i] = next;
        }
      }
      if (!any) {
        _mtTicker?.cancel();
        _mtTicker = null;
      }
      if (mounted) setState(() {});
    });
  }

  void _startMtDownload(int i) {
    if (_mtStatus[i] == PkgStatus.downloading) return;
    setState(() {
      _mtStatus[i] = PkgStatus.downloading;
      _mtProgress[i] = 0;
    });
    _ensureMtTicker();
  }

  void _pauseMt(int i) => setState(() => _mtStatus[i] = PkgStatus.paused);

  void _resumeMt(int i) {
    setState(() => _mtStatus[i] = PkgStatus.downloading);
    _ensureMtTicker();
  }

  void _cancelMt(int i) => setState(() {
        _mtStatus[i] = PkgStatus.idle;
        _mtProgress[i] = 0;
      });

  /// 查各语种模型是否已下载。
  ///
  /// 不放在 initState：一进页面就打十几次平台通道，既拖慢首屏，也会让
  /// widget 测试里挂起未完成的通道调用。改成用户真正要看语种列表时才查
  /// （点「按语种」按钮）。引擎不可用（无 GMS）时直接返回，保持全部「下载」态，
  /// 用户点了会拿到明确的降级提示。
  Future<void> _probeLangModels() async {
    if (_langProbed) return;
    _langProbed = true;
    if (!await _engine.isAvailable()) return;
    for (final l in Languages.available()) {
      final ok = await _engine.isModelDownloaded(l.code);
      if (!mounted) return;
      if (ok) setState(() => _langStatus[l.code] = PkgStatus.done);
    }
  }

  Future<void> _startLangDownload(String code) async {
    setState(() => _langStatus[code] = PkgStatus.downloading);
    final ok = await _engine.downloadModel(code);
    if (!mounted) return;
    if (ok) {
      setState(() => _langStatus[code] = PkgStatus.done);
      showProtoToast(context, context.t('toast.langAdded'));
      return;
    }
    // 失败要退回可重试态，否则按钮永远卡在「下载中」。
    setState(() => _langStatus[code] = PkgStatus.idle);
    final engineOk = await _engine.isAvailable();
    if (!mounted) return;
    showProtoToast(context, context.t(engineOk ? 'mt.langUnsupported' : 'mt.engineUnavailable'));
  }

  /// 原型 scrollToMtDetail()：选中 google 引擎后滚动到下方语种下载列表。
  void _scrollToMtDetail() {
    _probeLangModels();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _mtDetailKey.currentContext;
      if (ctx != null) Scrollable.ensureVisible(ctx, alignment: 0, duration: const Duration(milliseconds: 300));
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
    ('Qwen3-1.7B', ('mt3.m1b', 'mt3.m1i'), ('mt3.m2b', 'mt3.m2i'), ('mt3.m3b', 'mt3.m3i'), 'mt3.desc'),
  ];

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('res.title'), routeName: AppRoutes.home),
            Expanded(
              child: AnimatedBuilder(
                animation: _state,
                builder: (context, _) {
                  _maybeShowAllDone();
                  return SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SecHeader(title: context.t('res.asr'), fixedTag: context.t('res.fixed'), model: 'Qwen3-ASR 0.6B'),
                        _fixedCard(p: p, id: 'asr', meta: [
                          ('res.asr.m1', 'res.asr.m1s'), ('res.asr.m2', 'res.asr.m2s'), ('res.asr.m3', 'res.asr.m3s'),
                        ]),
                        SecHeader(title: context.t('res.tts'), fixedTag: context.t('res.fixed'), model: 'Kokoro-82M'),
                        _fixedCard(p: p, id: 'tts', meta: [
                          ('res.tts.m1', 'res.tts.m1s'), ('res.tts.m2', 'res.tts.m2s'), ('res.tts.m3', 'res.tts.m3s'),
                        ]),
                        SecHeader(title: context.t('res.mt'), chipTag: context.t('res.three')),
                        _mtSelect(p: p),
                        const SizedBox(height: 12),
                        KeyedSubtree(key: _mtDetailKey, child: _engineCard(p: p)),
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

  Widget _fixedCard({required Palette p, required String id, required List<(String, String)> meta}) {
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
                Expanded(child: _metaCell(b: m.$1, i: m.$2, p: p)),
                if (m != meta.last) const SizedBox(width: 8),
              ],
            ],
          ),
          const SizedBox(height: 12),
          _pkgActions(p: p, id: id),
        ],
      ),
    );
  }

  Widget _metaCell({required String b, required String i, required Palette p}) {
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
          Text(context.t(i), style: TextStyle(fontSize: 9, height: 1.5, color: p.t3), maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  /// 点「下载」。机型档位不满足时不进入下载态，直接用原型已有 toast 提示，
  /// 不新增禁用按钮样式（原型没有「设备不支持」这种视觉）。
  void _startPkg(String id) {
    if (_state.startDownload(id)) return;
    showProtoToast(context, context.t('toast.ramLow'));
  }

  Widget _pkgActions({required Palette p, required String id}) {
    final status = _state.status(id);
    if (status == PkgStatus.idle) {
      return Row(children: [
        _Btn(label: context.t('res.download'), icon: 'download', primary: true, p: p, onTap: () => _startPkg(id)),
      ]);
    }
    if (status == PkgStatus.downloading || status == PkgStatus.paused) {
      final pct = _state.progress(id).round();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(progress: pct / 100, pctText: '$pct%'),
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
    final usedMb = _state.usedMB(id) ?? (id == 'asr' ? 512 : 170);
    return Row(children: [
      _Btn(label: context.t('res.update'), primary: false, p: p, onTap: () => showProtoToast(context, context.t('toast.latest'))),
      const Spacer(),
      Text(context.t('res.usedMB', {'n': '$usedMb'}), style: TextStyle(fontSize: 11, color: p.t2)),
      const SizedBox(width: 8),
      _Btn(
        label: context.t('res.remove'),
        primary: false,
        p: p,
        onTap: () {
          _state.removePackage(id);
          showProtoToast(context, context.t('toast.removed', {'x': id == 'asr' ? 'Qwen3-ASR 0.6B' : 'Kokoro-82M'}));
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
            Expanded(child: Text(engines[_mt].$1, style: TextStyle(fontSize: 14, color: p.t1))),
            ProtoIconWidget('chev', size: 14, color: p.t3),
          ],
        ),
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
                builder: (dlgCtx, setDlgState) => Container(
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
            Expanded(child: Text(engines[i].$1, style: TextStyle(fontSize: 14, color: p.t1))),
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
          setState(() => _mt = 0);
          _scrollToMtDetail();
        },
      );
    }
    final st = _mtStatus[i] ?? PkgStatus.idle;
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
            setState(() => _mt = i);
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

  void _chooseMt(int i) {
    if (!mounted) return;
    setState(() => _mt = i);
    if (i == 0) return;
    // 原型 L2108-2111：qwen idle 直接下载，paused 直接继续。
    final st = _mtStatus[i] ?? PkgStatus.idle;
    if (st == PkgStatus.idle) {
      _startMtDownload(i);
    } else if (st == PkgStatus.paused) {
      _resumeMt(i);
    }
  }

  Widget _mtActions(Palette p, int i) {
    final st = _mtStatus[i] ?? PkgStatus.idle;
    if (st == PkgStatus.idle) {
      return Row(children: [_Btn(label: context.t('res.download'), icon: 'download', primary: true, p: p, onTap: () => _startMtDownload(i))]);
    }
    if (st == PkgStatus.downloading || st == PkgStatus.paused) {
      final pct = (_mtProgress[i] ?? 0).round();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PkgProgress(progress: pct / 100, pctText: '$pct%'),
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
    return Row(children: [
      _Btn(label: context.t('res.update'), primary: false, p: p, onTap: () => showProtoToast(context, context.t('toast.latest'))),
      const Spacer(),
      Text(context.t('res.usedMB', {'n': i == 1 ? '470' : '1150'}), style: TextStyle(fontSize: 11, color: p.t2)),
      const SizedBox(width: 8),
      _Btn(
        label: context.t('res.remove'),
        primary: false,
        p: p,
        onTap: () {
          setState(() {
            _mtStatus[i] = PkgStatus.idle;
            _mtProgress[i] = 0;
          });
          showProtoToast(context, context.t('toast.removed', {'x': engines[i].$1}));
        },
      ),
    ]);
  }

  Widget _engineCard({required Palette p}) {
    final e = engines[_mt];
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
            Expanded(child: _metaCell(b: e.$4.$1, i: e.$4.$2, p: p)),
          ]),
          const SizedBox(height: 12),
          Text(context.t(e.$5), style: TextStyle(fontSize: 11.5, height: 1.6, color: p.t2)),
          const SizedBox(height: 14),
          // 原型 L1951-1967：google 引擎在说明下方整块「离线语种包」；qwen 为整包操作。
          if (_mt == 0) _langSearchBox(p) else _mtActions(p, _mt),
          if (_mt == 0) ...[
            const SizedBox(height: 10),
            Text(context.t('res.langTitle'), style: TextStyle(fontSize: 11, color: p.t3)),
            const SizedBox(height: 10),
            _langChips(p),
          ],
        ],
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
    final filter = _langSearch.text.trim().toLowerCase();
    final all = Languages.available();
    final matched = filter.isEmpty
        ? all
        : all.where((l) =>
            l.zh.toLowerCase().contains(filter) || l.en.toLowerCase().contains(filter) || l.code.toLowerCase().contains(filter)).toList();
    if (matched.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(context.t('res.langEmpty'), style: TextStyle(fontSize: 12, color: p.t3)),
      );
    }
    return Column(
      children: [
        for (final l in matched) _langChip(l, p),
      ],
    );
  }

  Widget _langChip(Language l, Palette p) {
    final st = _langStatus[l.code] ?? PkgStatus.idle;
    final statusText = switch (st) {
      PkgStatus.downloading => context.t('res.downloading'),
      PkgStatus.done => context.t('res.installed'),
      _ => '',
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
              if (statusText.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(statusText, style: TextStyle(fontSize: 10, color: st == PkgStatus.done ? p.accent : p.t3)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 10),
        _Btn(
          label: st == PkgStatus.idle ? context.t('res.download') : st == PkgStatus.downloading ? context.t('res.downloading') : context.t('res.update'),
          icon: st == PkgStatus.idle ? 'download' : null,
          primary: st == PkgStatus.idle,
          enabled: st != PkgStatus.downloading,
          p: p,
          onTap: st == PkgStatus.idle
              ? () => _startLangDownload(l.code)
              : () => showProtoToast(context, context.t('toast.latest')),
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
              Text(label, style: TextStyle(fontSize: 11, color: primary ? Colors.white : p.t2)),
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
              if (icon != null) ...[ProtoIconWidget(icon!, size: 13, color: primary ? Colors.white : p.t2), const SizedBox(width: 8)],
              // 原型 .btn 为 letter-spacing:.02em
              Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.24, color: primary ? Colors.white : p.t1)),
            ],
          ),
        ),
      ),
    );
  }
}
