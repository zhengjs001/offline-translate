import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/languages.dart';
import '../../core/screen_awake.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-history：历史记录列表。
///
/// 默认主题用「白卡片 + 浅灰底」的分层卡片模式（参考图 2）：
/// 每张卡片自上而下是标题/时间、语种对、摘要原文、分隔线、图标 + 句数。
/// 首屏为空态（原型 historyItems=[]），保存翻译后写入列表。
class HistoryPage extends StatelessWidget {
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
    if (!AppStrings.of(context).isEn) return raw;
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
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);
    final isEn = AppStrings.of(context).isEn;
    // 问题 F：本页常亮。这里是 StatelessWidget，用 ScreenAwakeKeeper 这层壳
    // 顶替 initState / dispose 的 hold-release，布局完全不变（壳原样返回 child）。
    return ScreenAwakeKeeper(
      child: AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        // 每行把**记录本身**一起带着走：原来 onTap 用 `state.history[i]` 再取一次，
        // 而展示用的是 `rows[i]`，两处索引各取一遍。现在 settle 在同一份快照上，
        // 不会出现「点 A 进了 B」。
        final rows = state.history.map((e) {
          final pair = pairOf(e);
          final arrow = e.type == '面对面' ? faceArrow : oneWayArrow;
          final langs =
              '${Languages.label(pair.$1, isEn: isEn)} $arrow ${Languages.label(pair.$2, isEn: isEn)}';
          return (
            entry: e,
            icon: _iconFor(e.type),
            title: localizeHistory(e.type, context),
            langs: langs,
            preview: previewOf(e),
            time: timeLabel(e),
            count: countLabel(e, context),
          );
        }).toList();
        return Scaffold(
          // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
          body: SafeArea(top: false,
            child: Column(
              children: [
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
                      : ListView.separated(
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
                            return _RecordCard(
                              item: row,
                              p: p,
                              onTap: () {
                                state.selectHistory(row.entry);
                                AppNav.go(context, AppRoutes.historyDetail);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
      ),
    );
  }
}

/// 历史记录卡片（图 2）：白底圆角卡 + 轻阴影，无描边。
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
  final VoidCallback onTap;
  const _RecordCard({required this.item, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      // 必须显式 opaque：默认 deferToChild 只认子节点真正占据的矩形，
      // 卡片内边距与留白处点不动。
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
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
        child: Column(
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
        ),
      ),
    );
  }
}
