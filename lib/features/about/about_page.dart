import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-about：Logo + 应用名 + 版本 + 协议行 + 标语，1:1 还原。
class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('about.title'), routeName: AppRoutes.me),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Column(
                  children: [
                    const SizedBox(height: 30),
                    Container(
                      width: 96, height: 96,
                      decoration: BoxDecoration(
                        color: p.accentSoft,
                        border: Border.all(color: p.accentLine),
                        borderRadius: BorderRadius.circular(26),
                        boxShadow: [BoxShadow(color: p.accentSoft, blurRadius: 36)],
                      ),
                      child: ProtoIconWidget('aboutLogo', size: 46, color: p.accent),
                    ),
                    const SizedBox(height: 22),
                    Text(context.t('about.brandFull'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: p.t1)),
                    const SizedBox(height: 8),
                    Text(context.t('about.versionLine'), style: TextStyle(fontSize: 13, color: p.t2)),
                    const SizedBox(height: 28),
                    Container(
                      decoration: BoxDecoration(color: p.panel2, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(18)),
                      child: Column(
                        children: [
                          _AboutRow(label: context.t('about.agreement'), p: p),
                          _AboutRow(label: context.t('about.privacy'), withTopBorder: true, p: p),
                        ],
                      ),
                    ),
                    const SizedBox(height: 36),
                    Text(context.t('about.slogan'), style: TextStyle(fontSize: 12, letterSpacing: 0.6, color: p.t3)),
                    const SizedBox(height: 10),
                    Text(context.t('about.copyright'), style: TextStyle(fontSize: 12, color: p.t3)),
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

class _AboutRow extends StatelessWidget {
  final String label;
  final bool withTopBorder;
  final Palette p;
  const _AboutRow({required this.label, this.withTopBorder = false, required this.p});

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
          Expanded(child: Text(label, style: TextStyle(fontSize: 15, color: p.t1))),
          ProtoIconWidget('chev', size: 20, color: p.t3),
        ],
      ),
    );
  }
}
