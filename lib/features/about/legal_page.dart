import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:kunjingai_offline_translate/host.dart';


/// App 内打开的协议页（用户协议 / 隐私政策）。
///
/// 之前这两处是 `LaunchMode.externalApplication` 直接甩给系统浏览器 —— 用户点完
/// 就离开了 App，回来还得再切一次，观感上也不像「自己的协议」。
///
/// 现在用内嵌 WebView 打开**同一个公网地址**：
/// - 商店提审填的 URL 仍是 [AppLinks] 里那个公网页面，内容随官网更新，不用发版；
/// - **关闭 JavaScript**：协议页是静态 HTML，不需要脚本。少开一个执行环境，
///   既省事也避免第三方脚本影响 App 稳定性。
///
/// **导航策略：http/https 一律留在 App 内，只有非 http(s) 交给系统。**
///
/// 一开始写的是「host 与初始地址相同才放行，否则甩给浏览器」。线上立刻炸了：
/// `AppLinks` 指向的 `cdn2.dhefeng.com` 会 **301** 到主域 `dhefeng.com`，
/// 而 Android 的 `shouldOverrideUrlLoading` 对服务器 3xx 重定向同样会回调
/// （`isRedirect = true`），于是「点用户协议 → 浏览器弹出来」。
/// 比较 host 这条规则本质上是在赌「站点不会做跳转」，赌不起。
///
/// 现在只按 scheme 分流：`tel:` / `mailto:` / `weixin:` 这类 WebView 自己打不开的
/// 交给系统，其余全部 `navigate`。协议页是自家静态文档，不该有被困住的第三方页面；
/// 真出现站外链接，留在 App 内也比把用户踢出 App 强。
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
  /// WebView 底色是否已经按当前主题刷过（见 build 里的说明）。
  bool _bgApplied = false;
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
            if (target == null) return NavigationDecision.prevent;
            // WebView 打不开的 scheme（tel: / mailto: / intent: / weixin: …）
            // 才交给系统；http(s) 全部在 App 内继续导航。
            if (!isWebNavigationScheme(target)) {
              unawaited(_launchExternal(target));
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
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

  Future<void> _openExternal() => _launchExternal(Uri.parse(widget.url));

  /// 交给系统处理（浏览器 / 拨号 / 邮件）。
  ///
  /// 先取 messenger 再 await：await 之后 State 可能已经 dispose，拿不到 context。
  Future<void> _launchExternal(Uri uri) async {
    final messenger = ScaffoldMessenger.of(context);
    final failed = context.t('about.linkFailed');
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) throw StateError('launchUrl returned false');
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(failed)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // WebView 底噪色跟页面走：原来写死白色，深色模式点「隐私政策」先闪一下白屏
    // 再变暗，眼睛很难受。控制器在 initState 就建好了（那时读不到 Theme），
    // 所以在这里补一次，只补一次。
    if (!_bgApplied) {
      _bgApplied = true;
      _controller?.setBackgroundColor(p.bg);
    }
    return ProtoBackSwipe(
      edgeOverlay: true,
      child: Scaffold(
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

/// WebView 自己能处理的 scheme（http / https）。
///
/// 这是「点协议会不会跳到浏览器」的唯一判据：只有返回 false 的地址才交给系统。
///
/// 抽成顶层函数是为了能单测 —— 上一版这里判断的是 host 是否与初始地址一致，
/// 被 `cdn2.dhefeng.com → dhefeng.com` 的 301 打穿，而那部分逻辑没法在
/// widget 测试里跑到（测试环境没有 WebView 实现）。
@visibleForTesting
bool isWebNavigationScheme(Uri uri) {
  final s = uri.scheme.toLowerCase();
  return s == 'http' || s == 'https';
}
