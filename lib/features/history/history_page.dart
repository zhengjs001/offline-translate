import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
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
        _ => 'mic',
      };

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
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final saved = state.history
            .map((e) => (_iconFor(e.type), localizeHistory(e.summary, context), localizeHistory(e.meta, context)))
            .toList();
        final rows = saved;
        return Scaffold(
          // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
          body: SafeArea(top: false,
            child: Column(
              children: [
                ProtoTopNav(title: context.t('hist.title'), routeName: AppRoutes.home),
                Expanded(
                  child: rows.isEmpty
                      ? Center(child: Text(context.t('hist.empty'), style: TextStyle(fontSize: 13, color: p.t3)))
                      : ListView.separated(
                          padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                          itemCount: rows.length,
                          separatorBuilder: (_, _) => Divider(height: 1, color: p.line),
                          itemBuilder: (_, i) => _Row(
                            item: rows[i],
                            p: p,
                            onTap: () {
                              state.selectHistory(state.history[i]);
                              AppNav.go(context, AppRoutes.historyDetail);
                            },
                          ),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _Row extends StatelessWidget {
  final (String, String, String) item;
  final Palette p;
  final VoidCallback onTap;
  const _Row({required this.item, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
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
              child: ProtoIconWidget(item.$1, size: 18, color: p.t2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.$2, style: TextStyle(fontSize: 13.5, color: p.t1)),
                  const SizedBox(height: 3),
                  Text(item.$3, style: TextStyle(fontSize: 12, color: p.t2)),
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
