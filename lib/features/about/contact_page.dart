import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-contact：联系我们，1:1 还原。
class ContactPage extends StatelessWidget {
  const ContactPage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('contact.title'), routeName: AppRoutes.me),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Column(
                  children: [
                    const SizedBox(height: 30),
                    Text(context.t('contact.title'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: p.t1)),
                    const SizedBox(height: 8),
                    Text(context.t('contact.desc'), style: TextStyle(fontSize: 13, color: p.t2)),
                    const SizedBox(height: 28),
                    Container(
                      decoration: BoxDecoration(color: p.panel2, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(18)),
                      child: Column(
                        children: [
                          _ContactRow(icon: 'mail', label: context.t('contact.email'), value: 'support@offtranslate.app', p: p),
                          _ContactRow(icon: 'phone', label: context.t('contact.phone'), value: '400-800-1234', withTopBorder: true, p: p),
                        ],
                      ),
                    ),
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

class _ContactRow extends StatelessWidget {
  final String icon, label, value;
  final bool withTopBorder;
  final Palette p;
  const _ContactRow({required this.icon, required this.label, required this.value, this.withTopBorder = false, required this.p});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 17),
      decoration: BoxDecoration(
        border: withTopBorder ? Border(top: BorderSide(color: p.line)) : null,
      ),
      child: Row(
        children: [
          Container(width: 38, height: 38, decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(12)), child: ProtoIconWidget(icon, size: 19, color: p.accent)),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: TextStyle(fontSize: 13, color: p.t3)),
            const SizedBox(height: 3),
            Text(value, style: TextStyle(fontSize: 15, color: p.t1), overflow: TextOverflow.ellipsis),
          ])),
        ],
      ),
    );
  }
}
