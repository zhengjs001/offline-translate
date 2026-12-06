import 'dart:io' show Platform;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/routes.dart';
import '../../core/app_nav.dart';
import '../../app/tokens.dart';
import '../../core/app_links.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../about/legal_page.dart';
import '../shared/proto_icon.dart';

/// 首次启动的协议弹窗（一句告知 + 两个按钮，不做勾选框）。
///
/// 合规依据（国内 6 家 + Google Play 都会查）：
/// - 首次运行必须弹窗告知处理目的、方式、范围，取得**明示同意**后才可收集；
/// - 不得默认勾选、不得隐藏「不同意」；用户拒绝时不得有任何收集行为；
/// - 协议内容变更（[AppLinks.consentVersion] 升版）需重新取得同意。
///
/// 同意前不触达相机/麦克风/相册，也不发起联网请求，只渲染本地文案。
class ConsentPage extends StatefulWidget {
  const ConsentPage({super.key});

  @override
  State<ConsentPage> createState() => _ConsentPageState();
}

class _ConsentPageState extends State<ConsentPage> {
  bool _busy = false;
  late final TapGestureRecognizer _termsTap = TapGestureRecognizer()
    ..onTap = () => _openDoc(AppLinks.terms);
  late final TapGestureRecognizer _privacyTap = TapGestureRecognizer()
    ..onTap = () => _openDoc(AppLinks.privacy);

  @override
  void dispose() {
    _termsTap.dispose();
    _privacyTap.dispose();
    super.dispose();
  }

  /// 在 App 内打开协议页。
  ///
  /// 之前这里也是 `LaunchMode.externalApplication`：首次启动点「用户协议」
  /// 直接跳去浏览器，用户还没同意就先离开 App，回来常常找不到原来的弹窗。
  /// 现在 push 内嵌 WebView 页，返回即回到同意页，流程不断。
  Future<void> _openDoc(String url) async {
    final page = url == AppLinks.terms ? LegalPage.terms() : LegalPage.privacy();
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  Future<void> _accept() async {
    if (_busy) return;
    setState(() => _busy = true);
    final state = AppScope.of(context);
    await state.acceptConsent();
    if (!mounted) return;
    await AppNav.replace(context, AppRoutes.home);
  }

  Future<void> _decline() async {
    if (Platform.isAndroid) {
      // 不同意 → 不收集任何信息，直接退出。
      await SystemNavigator.pop();
      return;
    }
    // iOS 明确禁止 App 自杀式退出（App Store 审核 2.3.1），只告知，由用户自行关闭。
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.t('consent.exitTitle')),
        content: Text(ctx.t('consent.exitBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(ctx.t('consent.exitOk')),
          ),
        ],
      ),
    );
  }

  /// 把带占位符的正文拆成「普通文字 + 两个可点协议名」的富文本。
  List<InlineSpan> _bodySpans(BuildContext context, Palette p) {
    final base = TextStyle(fontSize: 13.5, height: 1.85, color: p.t2);
    final link = TextStyle(
      fontSize: 13.5, height: 1.85, color: p.accent, fontWeight: FontWeight.w600,
    );
    final marks = <(String, String, TapGestureRecognizer)>[
      ('{terms}', '《${context.t('about.agreement')}》', _termsTap),
      ('{privacy}', '《${context.t('about.privacy')}》', _privacyTap),
    ];
    final spans = <InlineSpan>[];
    var rest = context.t('consent.body');
    for (final (key, label, rec) in marks) {
      final i = rest.indexOf(key);
      if (i < 0) continue;
      if (i > 0) spans.add(TextSpan(text: rest.substring(0, i), style: base));
      spans.add(TextSpan(text: label, style: link, recognizer: rec));
      rest = rest.substring(i + key.length);
    }
    if (rest.isNotEmpty) spans.add(TextSpan(text: rest, style: base));
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);

    return Scaffold(
      backgroundColor: p.bg,
      body: Stack(
        children: [
          // 背景：品牌标 + 名称 + 标语（放在弹窗下方，别被挡住）
          Positioned.fill(
            child: Align(
              alignment: const Alignment(0, 0.72),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 78, height: 78,
                    decoration: BoxDecoration(
                      color: p.accentSoft,
                      border: Border.all(color: p.accentLine),
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Center(
                      child: ProtoIconWidget('aboutLogo', size: 40, color: p.accent),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    context.t('about.brandFull'),
                    style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: p.t1),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    context.t('about.slogan'),
                    style: TextStyle(fontSize: 12, letterSpacing: 0.5, color: p.t3),
                  ),
                ],
              ),
            ),
          ),

          // 遮罩
          Positioned.fill(
            child: ColoredBox(color: Colors.black.withValues(alpha: 0.06)),
          ),

          // 协议弹窗
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 30),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 340),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(22, 24, 22, 20),
                  decoration: BoxDecoration(
                    color: p.panel,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.12),
                        blurRadius: 30, offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        context.t('consent.title'),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700, color: p.t1,
                        ),
                      ),
                      const SizedBox(height: 14),
                      RichText(
                        textAlign: TextAlign.center,
                        text: TextSpan(children: _bodySpans(context, p)),
                      ),
                      const SizedBox(height: 22),
                      Row(
                        children: [
                          Expanded(
                            child: _DialogBtn(
                              label: context.t('consent.decline'),
                              p: p,
                              onTap: _busy ? null : _decline,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _DialogBtn(
                              label: context.t('consent.accept'),
                              p: p,
                              primary: true,
                              busy: _busy,
                              onTap: _busy ? null : _accept,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DialogBtn extends StatelessWidget {
  final String label;
  final Palette p;
  final bool primary;
  final bool busy;
  final VoidCallback? onTap;
  const _DialogBtn({
    required this.label,
    required this.p,
    this.primary = false,
    this.busy = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 46,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: primary ? p.accent : p.panel2,
          border: primary ? null : Border.all(color: p.line),
          borderRadius: BorderRadius.circular(12),
        ),
        child: busy && primary
            ? const SizedBox(
                width: 18, height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
              )
            : Text(
                label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: primary ? Colors.white : p.t1,
                ),
              ),
      ),
    );
  }
}
