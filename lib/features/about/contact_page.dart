import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';
import '../../app/host_routes.dart';


/// 高保真原型 s-contact：联系我们。
///
/// 与原型的一处刻意差异：**去掉了页面内的大标题和那句说明**。导航栏已经写着
/// 「联系我们」，进来再重复一遍纯属占地方，用户要的是邮箱和手机号。
class ContactPage extends StatelessWidget {
  const ContactPage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return ProtoBackSwipe(
      child: Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('contact.title'), from: HostRoutes.contact),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Column(
                  children: [
                    // 顶部标题与说明已去掉：导航栏已经写着「联系我们」，
                    // 进来再重复一遍 + 一句客套话，纯占地方。
                    const SizedBox(height: 20),
                    Container(
                      decoration: BoxDecoration(color: p.panel2, borderRadius: BorderRadius.circular(20)),
                      child: Column(
                        children: [
                          _ContactRow(icon: 'mail', label: context.t('contact.email'), value: '383990061@qq.com', p: p),
                          _ContactRow(icon: 'phone', label: context.t('contact.phone'), value: '15602478946', withTopBorder: true, p: p),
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      decoration: BoxDecoration(
        border: withTopBorder ? Border(top: BorderSide(color: p.line2)) : null,
      ),
      child: Row(
        children: [
          // 原型 1164 节：40×40 圆形，--tile 底（浅色纯白 / 深色白色 7%）+ t1 图标
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: dark ? p.panel2 : p.panel,
              shape: BoxShape.circle,
            ),
            child: ProtoIconWidget(icon, size: 20, color: p.t1),
          ),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: TextStyle(fontSize: 13, color: p.t2)),
            const SizedBox(height: 3),
            Text(value, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: p.t1), overflow: TextOverflow.ellipsis),
          ])),
        ],
      ),
    );
  }
}
