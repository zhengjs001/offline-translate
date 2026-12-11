import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/screen_awake.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-history：历史记录列表（四类图标 + 摘要 + 时间），1:1 还原。
/// 首屏为空态（原型 historyItems=[]），保存翻译后写入列表。
class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key});

  static String _iconFor(String type) => switch (type) {
        '文字翻译' => 'keyboard',
        '拍照翻译' => 'camera',
        '面对面' => 'chat',
        // 与首页 dock 的「同声听译」保持同一枚图标：列表里用 mic、首页用
        // interpret，同一个功能在两张图上长得不一样，用户会以为是两种入口。
        '同声听译' => 'interpret',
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
      '同声听译': 'hist.listen',
    }.entries) {
      s = s.replaceAll(e.key, context.t(e.value));
    }
    s = s.replaceAll('中文', context.t('lang.zh'));
    s = s.replaceAllMapped(RegExp(r'(\d+) 句'),
        (m) => context.t('hist.sentenceShort', {'n': m.group(1)!}));
    return s;
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);
    // 问题 F：本页常亮。这里是 StatelessWidget，用 ScreenAwakeKeeper 这层壳
    // 顶替 initState / dispose 的 hold-release，布局完全不变（壳原样返回 child）。
    return ScreenAwakeKeeper(
      child: AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        // 每行把**记录本身**一起带着走：原来 onTap 用 `state.history[i]` 再取一次，
        // 而展示用的是 `rows[i]`，两处索引各取一遍。现在 settle 在同一份快照上，
        // 不会出现「点 A 进了 B」。
        final rows = state.history
            .map((e) => (e, _iconFor(e.type), titleOf(e, context), localizeHistory(e.meta, context)))
            .toList();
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
                          padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                          itemCount: rows.length,
                          separatorBuilder: (_, _) => Divider(height: 1, color: p.line),
                          itemBuilder: (_, i) {
                            final row = rows[i];
                            return _Row(
                              item: row,
                              p: p,
                              onTap: () {
                                state.selectHistory(row.$1);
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

class _Row extends StatelessWidget {
  /// (记录本体, 图标, 标题, 副标题)
  final (HistoryEntry, String, String, String) item;
  final Palette p;
  final VoidCallback onTap;
  const _Row({required this.item, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      // 必须显式 opaque：默认 deferToChild 只认「子节点真正占据的矩形」，
      // 于是这一行里所有**空白**都不响应点击 —— 上下 15px 内边距、标题和副标题
      // 之间 3px 的间隙、以及标题右侧到箭头之间那一大片留白。
      // 文字少的那条（「文字翻译 · zh→en」）右侧空白特别宽，正好点在上面就
      // 完全没反应，看起来就像「这一条点不进去」。
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 4),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: p.panel2,
                border: Border.all(color: p.line),
                borderRadius: BorderRadius.circular(12),
              ),
              child: ProtoIconWidget(item.$2, size: 18, color: p.t2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.$3, style: TextStyle(fontSize: 13.5, color: p.t1)),
                  const SizedBox(height: 3),
                  Text(item.$4, style: TextStyle(fontSize: 12, color: p.t2)),
                ],
              ),
            ),
            ProtoIconWidget('chev', size: 18, color: p.t3),
          ],
        ),
      ),
    );
  }
}
