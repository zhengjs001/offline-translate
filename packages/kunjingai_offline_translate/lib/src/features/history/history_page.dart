import 'package:flutter/material.dart';

import '../../api/kunjingai_config.dart';
import '../../api/kunjingai_theme.dart';
import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/languages.dart';
import '../../core/screen_awake.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-history：翻译记录列表。
///
/// 默认主题用「白卡片 + 浅灰底」的分层卡片模式（参考图 2）：
/// 每张卡片自上而下是标题/时间、语种对、摘要原文、分隔线、图标 + 句数。
/// 首屏为空态（原型 historyItems=[]），保存翻译后写入列表。
///
/// 删除入口有两套，都在列表里：
/// * 单条：卡片左滑露出黑色胶囊删除按钮 → 点按钮 → 二次确认。
/// * 批量：长按卡片进入多选（顶栏「全选 / 已选择N项 / 完成」，底部删除栏）。
/// 详情页不再提供删除。
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  static String _iconFor(String type) => switch (type) {
        '文字翻译' => 'keyboard',
        '拍照翻译' => 'camera',
        // 与首页 dock 的「同传听译」保持同一枚图标。
        '同传听译' => 'headset',
        // 面对面是双向对话，用双箭头（与语种栏、详情页一致）。
        '面对面' => 'swap',
        _ => 'mic',
      };

  /// 面对面是**双向**对话（双方轮流说、交替翻译），语言对要用双箭头；
  /// 其余三类都是单向翻译（源语 → 目标语），保持单箭头。
  static const String faceArrow = '⇄';
  static const String oneWayArrow = '→';

  /// 列表标题「类型 · 源语→目标语」。
  ///
  /// 箭头按 [type] 重写，不照抄存下来的 summary：老记录（升级前）的面对面
  /// 存的是单向箭头，直接显示会和新记录一单一双、列表里看着像两种功能。
  static String titleOf(HistoryEntry e, BuildContext context) {
    final arrow = e.type == '面对面' ? faceArrow : oneWayArrow;
    final raw = e.summary
        .replaceAll(faceArrow, oneWayArrow)
        .replaceFirst(oneWayArrow, arrow);
    return localizeHistory(raw, context);
  }

  /// 历史条目是保存时的快照数据；切到英文界面时在展示层做姓名替换。
  /// 中文界面直接返回原文，保证既有文案与 golden 不变。
  static String localizeHistory(String raw, BuildContext context) {
    if (AppStrings.of(context).isZh) return raw;
    var s = raw;
    for (final e in const {
      '文字翻译': 'hist.text',
      '拍照翻译': 'hist.camera',
      '面对面': 'hist.face',
      '同传听译': 'hist.listen',
    }.entries) {
      s = s.replaceAll(e.key, context.t(e.value));
    }
    s = s.replaceAll('中文', context.t('lang.zh'));
    s = s.replaceAllMapped(RegExp(r'(\d+) 句'),
        (m) => context.t('hist.sentenceShort', {'n': m.group(1)!}));
    return s;
  }

  /// 记录自己的语言对；旧记录（未存 srcLang/tgtLang，落成默认 zh→en）从 summary 反解兜底。
  static (String, String) pairOf(HistoryEntry e) {
    final stored = (e.srcLang, e.tgtLang);
    if (stored != ('zh', 'en')) return stored;
    return _pairFromSummary(e.summary) ?? stored;
  }

  static (String, String)? _pairFromSummary(String summary) {
    final sep = summary.contains('→')
        ? '→'
        : (summary.contains('⇄') ? '⇄' : null);
    if (sep == null) return null;
    final parts = summary.split(sep);
    if (parts.length != 2) return null;
    final left = parts[0].contains(' · ') ? parts[0].split(' · ').last : parts[0];
    final a = Languages.codeOfLabel(left);
    final b = Languages.codeOfLabel(parts[1]);
    if (a == null || b == null || a == b) return null;
    return (a, b);
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// 卡片右上角时间：新记录存了 [HistoryEntry.createdAt] 显示 `MM-dd HH:mm`；
  /// 旧存档没有时间戳，退回 [HistoryEntry.meta] 里原有的 `HH:mm`。
  static String timeLabel(HistoryEntry e) {
    if (e.createdAt > 0) {
      final d = DateTime.fromMillisecondsSinceEpoch(e.createdAt);
      return '${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';
    }
    final parts = e.meta.split(' · ');
    return parts.length > 1 ? parts[1] : '';
  }

  /// 卡片底部句数（取自 meta 的数字部分）。
  static String countLabel(HistoryEntry e, BuildContext context) {
    final n = RegExp(r'\d+').firstMatch(e.meta)?.group(0) ?? '0';
    return context.t('hist.sentenceShort', {'n': n});
  }

  /// 卡片中间摘要原文：单行，优先原文，空则退回译文。
  static String previewOf(HistoryEntry e) {
    final raw = e.src.trim().isNotEmpty ? e.src.trim() : e.mt.trim();
    return raw.replaceAll(RegExp(r'\s+'), ' ');
  }

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  /// 左滑展开的那一条（同一时间只允许一张展开）。
  String? _openKey;

  /// 删除胶囊展开期间（[_openKey] 非空）暂停整页右滑返回：
  /// 这时的右滑只用来把卡片推回原位、收起删除按钮，不该返回上一页。
  final ValueNotifier<bool> _swipeBackSuppressed = ValueNotifier(false);

  /// 多选模式与已选中的记录 key。
  bool _selecting = false;
  final Set<String> _selected = {};

  @override
  void dispose() {
    _swipeBackSuppressed.dispose();
    super.dispose();
  }

  /// 把「是否有卡片左滑展开」同步给外层右滑返回手势。所有改 [_openKey] 的地方
  /// 都要调用它；收起手势结束（onOpenChanged(false)）才放开，拖拽过程中保持抑制。
  void _syncSwipeBackGuard() => _swipeBackSuppressed.value = _openKey != null;

  void _closeSwipe() {
    if (_openKey != null) {
      setState(() => _openKey = null);
      _syncSwipeBackGuard();
    }
  }

  void _enterSelect(HistoryEntry e) {
    setState(() {
      _selecting = true;
      _openKey = null;
      _selected
        ..clear()
        ..add(e.key);
    });
    _syncSwipeBackGuard();
  }

  void _exitSelect() {
    if (!_selecting && _selected.isEmpty) return;
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggle(HistoryEntry e) {
    setState(() {
      if (!_selected.remove(e.key)) _selected.add(e.key);
    });
  }

  void _toggleAll(List<HistoryEntry> all) {
    final keys = all.map((e) => e.key).toSet();
    setState(() {
      if (keys.isNotEmpty && _selected.containsAll(keys)) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(keys);
      }
    });
  }

  /// 二次确认后删除 [keys] 对应的记录；删除完成自动收起左滑并退出多选。
  Future<void> _confirmDelete(Set<String> keys) async {
    if (keys.isEmpty) return;
    final state = AppScope.of(context);
    final ok = await showDeleteHistoryDialog(context);
    if (!mounted) return;
    if (!ok) {
      // 取消：留在多选模式（若来自左滑则把卡片收回）。
      if (!_selecting) {
        setState(() => _openKey = null);
        _syncSwipeBackGuard();
      }
      return;
    }
    for (final k in keys) {
      state.removeHistory(k);
    }
    if (!mounted) return;
    setState(() {
      _openKey = null;
      _selecting = false;
      _selected.clear();
    });
    _syncSwipeBackGuard();
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);
    final zh = AppStrings.of(context).isZh;
    // 问题 F：本页常亮。用 ScreenAwakeKeeper 这层壳顶替
    // initState / dispose 的 hold-release，布局完全不变（壳原样返回 child）。
    return ScreenAwakeKeeper(
      child: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          // 每行把**记录本身**一起带着走：原来 onTap 用 `state.history[i]` 再取一次，
          // 而展示用的是 `rows[i]`，两处索引各取一遍。现在 settle 在同一份快照上，
          // 不会出现「点 A 进了 B」。
          final rows = state.history.map((e) {
            final pair = HistoryPage.pairOf(e);
            final arrow =
                e.type == '面对面' ? HistoryPage.faceArrow : HistoryPage.oneWayArrow;
            final langs =
                '${Languages.label(pair.$1, zh: zh)} $arrow ${Languages.label(pair.$2, zh: zh)}';
            return (
              entry: e,
              icon: HistoryPage._iconFor(e.type),
              title: HistoryPage.localizeHistory(e.type, context),
              langs: langs,
              preview: HistoryPage.previewOf(e),
              time: HistoryPage.timeLabel(e),
              count: HistoryPage.countLabel(e, context),
            );
          }).toList();

          // 已选集合只认当前还存在的记录（外部改动删掉了也能自愈）。
          final existingKeys = rows.map((r) => r.entry.key).toSet();
          final selectedKeys = _selected.where(existingKeys.contains).toSet();
          final selectedCount = selectedKeys.length;
          final allSelected = rows.isNotEmpty && selectedCount == rows.length;

          final Widget body = ProtoBackground(
            suppressBackSwipe: _swipeBackSuppressed,
            child: Scaffold(
            // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
            body: SafeArea(
              top: false,
              child: Column(
                children: [
                  if (_selecting)
                    _SelectTopNav(
                      title: context.t('hist.selectedCount', {'n': '$selectedCount'}),
                      allSelected: allSelected,
                      onToggleAll: () => _toggleAll(rows.map((r) => r.entry).toList()),
                      onDone: _exitSelect,
                    )
                  else
                    ProtoTopNav(title: context.t('hist.title'), from: AppRoutes.history),
                  Expanded(
                    child: rows.isEmpty
                        // 原型 .empty-tip{padding:48px 20px} + .body 左右 18：贴顶不居中
                        ? Padding(
                            padding: const EdgeInsets.fromLTRB(38, 48, 38, 0),
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: Text(
                                context.t('hist.empty'),
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13, color: p.t3),
                              ),
                            ),
                          )
                        : NotificationListener<ScrollNotification>(
                            // 列表一滚就收回左滑展开的那张，避免滚动时按钮跟着跑。
                            onNotification: (n) {
                              if (_openKey != null && n is ScrollStartNotification) {
                                _closeSwipe();
                              }
                              return false;
                            },
                            child: ListView.separated(
                              padding: EdgeInsets.fromLTRB(
                                14,
                                14,
                                14,
                                MediaQuery.paddingOf(context).bottom + 28,
                              ),
                              itemCount: rows.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 10),
                              itemBuilder: (_, i) {
                                final row = rows[i];
                                final entry = row.entry;
                                final selected = selectedKeys.contains(entry.key);
                                return _SwipeableRecord(
                                  key: ValueKey(entry.key),
                                  open: _openKey == entry.key,
                                  // 多选模式下禁用左滑，避免两种删除入口混在一起。
                                  swipeEnabled: !_selecting,
                                  onOpenChanged: (open) {
                                    if (open) {
                                      setState(() => _openKey = entry.key);
                                    } else if (_openKey == entry.key) {
                                      setState(() => _openKey = null);
                                    }
                                    _syncSwipeBackGuard();
                                  },
                                  onDeleteTap: () => _confirmDelete({entry.key}),
                                  onTap: () {
                                    if (_selecting) {
                                      _toggle(entry);
                                      return;
                                    }
                                    // 有卡片展开时：点哪里都只是收起，不跳详情。
                                    if (_openKey != null) {
                                      _closeSwipe();
                                      return;
                                    }
                                    state.selectHistory(entry);
                                    AppNav.go(context, AppRoutes.historyDetail);
                                  },
                                  onLongPress:
                                      _selecting ? null : () => _enterSelect(entry),
                                  child: _RecordCard(
                                    item: row,
                                    p: p,
                                    selecting: _selecting,
                                    selected: selected,
                                  ),
                                );
                              },
                            ),
                          ),
                  ),
                  if (_selecting)
                    _SelectDeleteBar(
                      enabled: selectedCount > 0,
                      onTap: () => _confirmDelete(selectedKeys),
                    ),
                ],
              ),
            ),
          ));

          // 多选模式下系统返回先退出多选、留在列表页；再按才离开页面。
          return PopScope(
            canPop: !_selecting,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && _selecting) _exitSelect();
            },
            child: body,
          );
        },
      ),
    );
  }
}

/// 左滑容器：卡片向左平移露出右侧黑色胶囊删除按钮；一次只有一张展开。
class _SwipeableRecord extends StatefulWidget {
  final bool open;
  final bool swipeEnabled;
  final ValueChanged<bool> onOpenChanged;
  final VoidCallback onDeleteTap;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget child;

  const _SwipeableRecord({
    super.key,
    required this.open,
    required this.swipeEnabled,
    required this.onOpenChanged,
    required this.onDeleteTap,
    required this.onTap,
    required this.onLongPress,
    required this.child,
  });

  @override
  State<_SwipeableRecord> createState() => _SwipeableRecordState();
}

class _SwipeableRecordState extends State<_SwipeableRecord>
    with SingleTickerProviderStateMixin {
  /// 露出的删除区宽度（按钮 44 + 左右各 6）。
  static const double _reveal = 56;

  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _c.value = widget.open ? 1 : 0;
  }

  @override
  void didUpdateWidget(covariant _SwipeableRecord old) {
    super.didUpdateWidget(old);
    if (old.open != widget.open && !_dragging) {
      if (widget.open) {
        _c.animateTo(1, curve: Curves.easeOut);
      } else {
        _c.animateTo(0, curve: Curves.easeOut);
      }
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _onDragStart(DragStartDetails _) => _dragging = true;

  void _onDragUpdate(DragUpdateDetails d) {
    _c.value = (_c.value - d.delta.dx / _reveal).clamp(0.0, 1.0);
  }

  void _settle(double velocityX) {
    _dragging = false;
    final open = velocityX < -250
        ? true
        : (velocityX > 250 ? false : _c.value >= 0.5);
    if (open) {
      _c.animateTo(1, curve: Curves.easeOut);
    } else {
      _c.animateTo(0, curve: Curves.easeOut);
    }
    widget.onOpenChanged(open);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final v = _c.value;
        final p = Tokens.of(context);
        return Stack(
          // 卡片往左移出自身边界 56px，默认 hardEdge 会把左侧裁掉一条。
          clipBehavior: Clip.none,
          children: [
            if (v > 0.001)
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                width: _reveal,
                child: LayoutBuilder(
                  builder: (context, c) {
                    // 高度与卡片完全一致（截图要求），底色/图标与弹窗里的删除按钮同款：
                    // 皮肤主色底（p.accent）+ onAccent 图标。
                    return Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: Semantics(
                          button: true,
                          label: context.t('hist.delete'),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onDeleteTap,
                            child: Container(
                              key: const Key('hist-swipe-delete'),
                              width: 44,
                              height: c.maxHeight,
                              // 底色/图标跟随弹窗右侧主按钮（primaryBg/primaryFg）：
                              // awei 黑底黄图标、追豆蓝底黑图标、默认与 VUB 主色底白图标。
                              decoration: BoxDecoration(
                                color: p.primaryBg,
                                borderRadius: BorderRadius.circular(22),
                              ),
                              child: Center(
                                child: ProtoIconWidget('trash', size: 20, color: p.primaryFg),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            Transform.translate(
              offset: Offset(-_reveal * v, 0),
              child: GestureDetector(
                // 必须显式 opaque：默认 deferToChild 只认子节点真正占据的矩形，
                // 卡片内边距与留白处点不动。
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                onLongPress: widget.onLongPress,
                onHorizontalDragStart: widget.swipeEnabled ? _onDragStart : null,
                onHorizontalDragUpdate: widget.swipeEnabled ? _onDragUpdate : null,
                onHorizontalDragEnd: widget.swipeEnabled
                    ? (d) => _settle(d.velocity.pixelsPerSecond.dx)
                    : null,
                onHorizontalDragCancel:
                    widget.swipeEnabled ? () => _settle(0) : null,
                child: widget.child,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 多选模式顶栏：左「全选/取消全选」、中「已选择N项」、右「完成」。
class _SelectTopNav extends StatelessWidget {
  final String title;
  final bool allSelected;
  final VoidCallback onToggleAll;
  final VoidCallback onDone;

  const _SelectTopNav({
    required this.title,
    required this.allSelected,
    required this.onToggleAll,
    required this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final mode = KunjingAiTheme.config.value.chrome.topNav;
    // 与 ProtoTopNav 同一套顶部留白规则。
    final padTop = mode == KunjingAiTopNav.minimal || mode == KunjingAiTopNav.none
        ? MediaQuery.paddingOf(context).top + 8
        : Tokens.topnavPadTop;
    final showBg = mode != KunjingAiTopNav.minimal;
    return Container(
      decoration: showBg
          ? BoxDecoration(
              color: p.panel,
              border: Border(bottom: BorderSide(color: p.line)),
            )
          : null,
      padding: EdgeInsets.only(
        top: padTop,
        left: Tokens.topnavPadH - 4,
        right: Tokens.topnavPadH - 4,
        bottom: Tokens.topnavPadBottom,
      ),
      child: SizedBox(
        height: 32,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: _TopTextButton(
                label: context.t(allSelected ? 'hist.unselectAll' : 'hist.selectAll'),
                color: p.t2,
                onTap: onToggleAll,
              ),
            ),
            Text(
              title,
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: p.t1),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: _TopTextButton(
                label: context.t('hist.done'),
                color: p.t1,
                bold: true,
                onTap: onDone,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TopTextButton extends StatelessWidget {
  final String label;
  final Color color;
  final bool bold;
  final VoidCallback onTap;
  const _TopTextButton({
    required this.label,
    required this.color,
    this.bold = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 14,
            fontWeight: bold ? FontWeight.w600 : FontWeight.w500,
            color: color,
          ),
        ),
      ),
    );
  }
}

/// 多选模式底部删除栏：未选中任何项时置灰不可点。
class _SelectDeleteBar extends StatelessWidget {
  final bool enabled;
  final VoidCallback onTap;
  const _SelectDeleteBar({required this.enabled, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final fg = enabled ? p.t1 : p.t3.withValues(alpha: 0.45);
    return Container(
      key: const Key('hist-delete-bar'),
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(top: BorderSide(color: p.line)),
      ),
      child: SafeArea(
        top: false,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          child: SizedBox(
            height: 56,
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ProtoIconWidget('trash', size: 20, color: fg),
                  const SizedBox(width: 8),
                  Text(
                    context.t('hist.delete'),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 翻译记录卡片（图 2）：白底圆角卡 + 轻阴影，无描边。
class _RecordCard extends StatelessWidget {
  /// (记录本体, 图标, 标题, 语种对, 摘要, 时间, 句数)
  final ({
    HistoryEntry entry,
    String icon,
    String title,
    String langs,
    String preview,
    String time,
    String count,
  }) item;
  final Palette p;

  /// 多选模式：左侧显示圆形勾选框。
  final bool selecting;
  final bool selected;

  const _RecordCard({
    required this.item,
    required this.p,
    this.selecting = false,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: p.t1,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              item.time,
              style: TextStyle(fontSize: 12, color: p.t3),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Text(
          item.langs,
          style: TextStyle(fontSize: 12, color: p.t2),
        ),
        const SizedBox(height: 10),
        Text(
          item.preview,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13.5, height: 1.35, color: p.t1),
        ),
        const SizedBox(height: 10),
        Divider(height: 1, thickness: 1, color: p.line),
        const SizedBox(height: 8),
        Row(
          children: [
            ProtoIconWidget(item.icon, size: 15, color: p.t2),
            const SizedBox(width: 6),
            Text(
              item.count,
              style: TextStyle(fontSize: 12, color: p.t2),
            ),
          ],
        ),
      ],
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(18),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 14,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: selecting
          ? Row(
              children: [
                _SelectDot(selected: selected, p: p),
                const SizedBox(width: 12),
                Expanded(child: content),
              ],
            )
          : content,
    );
  }
}

/// 多选勾选圆点：选中 = 主色实心圆 + 白色对勾；未选 = 灰色空心圆。
class _SelectDot extends StatelessWidget {
  final bool selected;
  final Palette p;
  const _SelectDot({required this.selected, required this.p});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? p.accent : Colors.transparent,
        border: Border.all(color: selected ? p.accent : p.t3, width: 1.6),
      ),
      child: selected
          ? Center(child: ProtoIconWidget('check', size: 13, color: p.onAccent))
          : null,
    );
  }
}
