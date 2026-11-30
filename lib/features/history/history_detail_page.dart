import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../history/history_page.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-history-detail：语种栏 + 原文/译文详情卡 + 元信息，1:1 还原。
class HistoryDetailPage extends StatelessWidget {
  const HistoryDetailPage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final entry = AppScope.of(context).selectedHistory;
    final src = entry?.src ?? '你好，很高兴认识你。';
    final mt = entry?.mt ?? 'Hello, nice to meet you.';
    final source = HistoryPage.localizeHistory(entry?.type ?? '同声听译', context);
    final metaParts = HistoryPage.localizeHistory(entry?.meta ?? '3 句 · 12:30', context).split(' · ');
    final sentenceCount = metaParts.isNotEmpty ? metaParts[0] : context.t('hist.sentenceShort', {'n': '3'});
    final time = metaParts.length > 1 ? metaParts[1] : '12:30';
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('hist.detail'), routeName: AppRoutes.history),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _Pill(text: context.t('lang.zh'), p: p),
                        const SizedBox(width: 16),
                        ProtoIconWidget('swap', size: 20, color: p.t2),
                        const SizedBox(width: 16),
                        _Pill(text: context.t('lang.en'), p: p),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _DetailCard(label: context.t('hist.srcLabel'), text: src, p: p),
                    _DetailCard(label: context.t('hist.mtLabel'), text: mt, isMt: true, p: p),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 14,
                      runSpacing: 6,
                      children: [
                        _Meta(label: context.t('hist.metaSource'), value: source, p: p),
                        _Meta(label: context.t('hist.metaTime'), value: time, p: p),
                        _Meta(label: context.t('hist.metaCount'), value: sentenceCount, p: p),
                      ],
                    ),
                    const SizedBox(height: 28),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final String text;
  final Palette p;
  const _Pill({required this.text, required this.p});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: p.panel2,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Text(text, style: TextStyle(fontSize: 14, color: p.t1)),
    );
  }
}

/// 原型 .detail-meta：label 用 t3，b 值用 t2 / w500。
class _Meta extends StatelessWidget {
  final String label, value;
  final Palette p;
  const _Meta({required this.label, required this.value, required this.p});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: p.t3)),
        Text(value, style: TextStyle(fontSize: 11.5, color: p.t2, fontWeight: FontWeight.w500)),
      ],
    );
  }
}

class _DetailCard extends StatelessWidget {
  final String label, text;
  final bool isMt;
  final Palette p;
  const _DetailCard({required this.label, required this.text, this.isMt = false, required this.p});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(label, style: TextStyle(fontSize: 11, color: p.t3)),
            const Spacer(),
            GestureDetector(
              onTap: () => showProtoToast(context, context.t('toast.speak', {'x': text})),
              child: Container(
                width: 32, height: 32,
                decoration: BoxDecoration(color: p.panel2, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(10)),
                child: ProtoIconWidget('speaker', size: 16, color: p.t2),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          Text(text, style: TextStyle(fontSize: 14.5, height: 1.6, color: isMt ? p.t2 : p.t1)),
        ],
      ),
    );
  }
}
