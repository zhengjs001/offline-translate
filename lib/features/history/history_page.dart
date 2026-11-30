import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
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

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final saved = state.history
            .map((e) => (_iconFor(e.type), e.summary, e.meta))
            .toList();
        final rows = saved;
        return Scaffold(
          // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
          body: SafeArea(top: false,
            child: Column(
              children: [
                ProtoTopNav(title: '历史记录', routeName: AppRoutes.home),
                Expanded(
                  child: rows.isEmpty
                      ? Center(child: Text('暂无翻译记录，完成翻译后会保存在这里', style: TextStyle(fontSize: 13, color: p.t3)))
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
