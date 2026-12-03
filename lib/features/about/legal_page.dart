import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../app/tokens.dart';
import '../../core/app_links.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_scaffold.dart';

/// App 内打开的协议页（用户协议 / 隐私政策）。
///
/// 之前这两处是 `LaunchMode.externalApplication` 直接甩给系统浏览器 —— 用户点完
/// 就离开了 App，回来还得再切一次，观感上也不像「自己的协议」。
///
/// 现在用内嵌 WebView 打开**同一个公网地址**：
/// - 商店提审填的 URL 仍是 [AppLinks] 里那个公网页面，内容随官网更新，不用发版；
/// - 只放行初始域名，页内点到别的站会转交系统浏览器，避免把第三方页面困在 App 里；
/// - **关闭 JavaScript**：协议页是静态 HTML，不需要脚本。少开一个执行环境，
///   既省事也避免第三方脚本影响 App 稳定性。
///
/// 非 Android/iOS（桌面、单测、golden）没有 WebView 实现，直接给降级提示 +
/// 「用浏览器打开」，不实例化任何平台视图。
class LegalPage extends StatefulWidget {
  /// 标题文案键（`about.agreement` / `about.privacy`）。
  final String titleKey;
  final String url;

  const LegalPage({super.key, required this.titleKey, required this.url});

  /// 用户协议（服务条款）。
  factory LegalPage.terms() => const LegalPage(titleKey: 'about.agreement', url: AppLinks.terms);

  /// 隐私政策（个人信息保护）。
  factory LegalPage.privacy() => const LegalPage(titleKey: 'about.privacy', url: AppLinks.privacy);

  @override
  State<LegalPage> createState() => _LegalPageState();
}

class _LegalPageState extends State<LegalPage> {
  /// 只有移动端才有 WebView 实现。
  bool get _hasWebView => Platform.isAndroid || Platform.isIOS;

  WebViewController? _controller;
  int _progress = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (!_hasWebView) return;
    _controller = _buildController();
  }

  WebViewController _buildController() {
    final controller = WebViewController()
      // 协议是静态文档，不需要脚本。
      ..setJavaScriptMode(JavaScriptMode.disabled)
      ..setBackgroundColor(const Color(0xFFFFFFFF))
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (v) {
            if (!mounted) return;
            setState(() => _progress = v);
          },
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() => _error = null);
          },
          onPageFinished: (_) {
            if (!mounted) return;
            setState(() => _progress = 100);
          },
          onWebResourceError: (e) {
            // 只关心主文档失败：图片/字体加载失败不该把整页判成打不开。
            if (e.isForMainFrame != true) return;
            if (!mounted) return;
            setState(() => _error = e.description);
          },
          onNavigationRequest: (req) {
            final target = Uri.tryParse(req.url);
            final home = Uri.tryParse(widget.url);
            if (target == null) return NavigationDecision.prevent;
            if (target.host == home?.host) return NavigationDecision.navigate;
            // 页内点到外链：交给系统浏览器，别把第三方站困在我们自己的壳里。
            unawaited(launchUrl(target, mode: LaunchMode.externalApplication));
            return NavigationDecision.prevent;
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.url));
    return controller;
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _error = null;
      _progress = 0;
    });
    _controller?.loadRequest(Uri.parse(widget.url));
  }

  Future<void> _openExternal() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final ok = await launchUrl(Uri.parse(widget.url), mode: LaunchMode.externalApplication);
      if (!ok) throw Exception('launchUrl returned false');
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(context.t('about.linkFailed'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            ProtoTopNav(
              title: context.t(widget.titleKey),
              // push 进来的页面，返回就是 pop，不走 AppNav 的路由表。
              onBack: () async {
                if (Navigator.of(context).canPop()) Navigator.of(context).pop();
              },
            ),
            // 顶部细进度条：只加载中显示，读完就撤，不占布局高度。
            SizedBox(
              height: 2,
              child: _progress > 0 && _progress < 100
                  ? LinearProgressIndicator(value: _progress / 100, minHeight: 2, color: p.accent)
                  : null,
            ),
            Expanded(child: _body(p)),
          ],
        ),
      ),
    );
  }

  Widget _body(Palette p) {
    if (!_hasWebView) return _fallback(p);
    if (_error != null) return _failure(p);
    final controller = _controller;
    if (controller == null) return const SizedBox.shrink();
    return WebViewWidget(controller: controller);
  }

  /// 桌面 / 测试环境：没有 WebView 实现，给一句说明和浏览器出口。
  Widget _fallback(Palette p) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.t('legal.noWebView'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, height: 1.6, color: p.t2),
            ),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: _openExternal,
              child: Text(context.t('legal.openExternal')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _failure(Palette p) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.t('legal.failed'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, height: 1.6, color: p.t2),
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OutlinedButton(onPressed: _reload, child: Text(context.t('legal.retry'))),
                const SizedBox(width: 12),
                TextButton(onPressed: _openExternal, child: Text(context.t('legal.openExternal'))),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
