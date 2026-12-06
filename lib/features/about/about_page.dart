import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

import 'legal_page.dart';
import '../../app/host_routes.dart';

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
            ProtoTopNav(title: context.t('about.title'), from: HostRoutes.about),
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
                      // Container 给了 96 紧约束，不包 Center 会把 46px 图标拉满
                      child: Center(child: ProtoIconWidget('aboutLogo', size: 46, color: p.accent)),
                    ),
                    const SizedBox(height: 22),
                    Text(context.t('about.brandFull'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: p.t1)),
                    const SizedBox(height: 8),
                    _VersionTap(
                      text: context.t('about.versionLine'),
                      style: TextStyle(fontSize: 13, color: p.t2),
                    ),
                    const SizedBox(height: 28),
                    Container(
                      decoration: BoxDecoration(color: p.panel2, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(18)),
                      child: Column(
                        children: [
                          _AboutRow(
                            label: context.t('about.agreement'),
                            p: p,
                            onTap: () => _openLegal(context, LegalPage.terms()),
                          ),
                          _AboutRow(
                            label: context.t('about.privacy'),
                            withTopBorder: true,
                            p: p,
                            onTap: () => _openLegal(context, LegalPage.privacy()),
                          ),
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

/// 在 App 内打开协议页。
///
/// 之前是 `LaunchMode.externalApplication` 甩给系统浏览器 —— 用户一点就离开
/// App，回来还要再切一次。现在 push 一个内嵌 WebView 页，加载的仍是同一个
/// 公网地址（商店提审填的就是它），内容不变，只是换了展示位置。
void _openLegal(BuildContext context, LegalPage page) {
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
}

class _AboutRow extends StatelessWidget {
  final String label;
  final bool withTopBorder;
  final Palette p;
  final VoidCallback? onTap;
  const _AboutRow({
    required this.label,
    this.withTopBorder = false,
    required this.p,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Container(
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
        ),
      ),
    );
  }
}

/// 版本号：连点 7 次进入隐藏自检页。
///
/// **为什么藏在这里**：iOS 开发走「Windows 写码 → Actions 编译 → TestFlight 装机」，
/// 没有 Xcode、看不到控制台。通道注册、内存、模型落盘都只能靠自检页拿实测值，
/// 但它不该出现在普通用户视野里（审核也会问「这页是干什么的」）。
///
/// 2 秒内没接着点就清零：避免用户几次误触（关页面时连按返回位置）凑够 7 次。
class _VersionTap extends StatefulWidget {
  const _VersionTap({required this.text, required this.style});

  final String text;
  final TextStyle style;

  @override
  State<_VersionTap> createState() => _VersionTapState();
}

class _VersionTapState extends State<_VersionTap> {
  static const _need = 7;
  static const _window = Duration(seconds: 2);

  int _count = 0;
  DateTime? _lastTap;

  void _onTap() {
    final now = DateTime.now();
    if (_lastTap != null && now.difference(_lastTap!) > _window) {
      _count = 0;
    }
    _lastTap = now;
    _count++;
    if (_count < _need) return;
    _count = 0;
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const SelfCheckPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    // **不额外加 Padding**：这一行与上面的 Logo / 应用名是同一套居中布局，
    // 加内边距会把这行往下推 6px，golden 基线整张要重录。热区靠
    // `HitTestBehavior.opaque` 撑满文字本身即可 —— 连点 7 次是开发自己用的。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _onTap,
      child: Text(widget.text, style: widget.style),
    );
  }
}
