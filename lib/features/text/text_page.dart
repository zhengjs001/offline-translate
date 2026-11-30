import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-text：语种栏 + 输入框 + 清空/翻译 + 译文区 + 复制，1:1 还原。
/// 一期交互全桩（原型桩译文），离开未保存确认见 W4。
class TextPage extends StatefulWidget {
  const TextPage({super.key});

  @override
  State<TextPage> createState() => _TextPageState();
}

class _TextPageState extends State<TextPage> {
  final _controller = TextEditingController();
  String _result = '';
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    // TC-TX-06：有原文或译文且未保存时，离开需确认。
    AppNav.registerUnsaved(
      AppRoutes.text,
      () => !_saved && (_result.isNotEmpty || _controller.text.trim().isNotEmpty),
      onSaved: () => setState(() => _saved = true),
    );
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.text);
    _controller.dispose();
    super.dispose();
  }

  /// 打开语种弹窗（选择源 / 目标），结果写入全局状态。
  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.text);
    final current = isSrc ? pair.$1 : pair.$2;
    final picked = await showLangPicker(
      context,
      title: isSrc ? '选择源语言' : '选择目标语言',
      currentCode: current,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.text, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    return l.isEmpty ? '未知语种' : (l.first.code == 'en' ? l.first.en : l.first.zh);
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            const ProtoTopNav(title: '文字翻译', routeName: AppRoutes.home),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    AnimatedBuilder(
                      animation: AppScope.of(context),
                      builder: (context, _) {
                        final pair = AppScope.of(context).langPair(AppRoutes.text);
                        return LangBar(
                          src: _langName(pair.$1),
                          tgt: _langName(pair.$2),
                          swappable: false,
                          onTapSrc: () => _pickLang(true),
                          onTapTgt: () => _pickLang(false),
                        );
                      },
                    ),
                    // .text-input min-height 150 radius 18
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(minHeight: 150),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: p.panel2,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: TextField(
                        controller: _controller,
                        maxLines: null,
                        style: TextStyle(fontSize: 15, color: p.t1, height: 1.5),
                        decoration: InputDecoration(
                          hintText: '输入要翻译的文字…',
                          hintStyle: TextStyle(fontSize: 15, color: p.t3),
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        _SmallBtn(label: '清空', primary: false, p: p, onTap: () => setState(() { _controller.clear(); _result = ''; _saved = false; })),
                        const SizedBox(width: 10),
                        _SmallBtn(label: '翻译', primary: true, p: p, onTap: () {
                          if (_controller.text.trim().isEmpty) {
                            showProtoToast(context, '请输入要翻译的文字');
                            return;
                          }
                          setState(() => _result = 'Hello, nice to meet you.');
                        }),
                      ],
                    ),
                    const SizedBox(height: 14),
                    // .text-out min-height 96 radius 18
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(minHeight: 96),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: p.panel2,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: _result.isEmpty
                          ? Text('译文将显示在这里', style: TextStyle(fontSize: 13, color: p.t3))
                          : Row(
                              children: [
                                Expanded(child: Text(_result, style: TextStyle(fontSize: 15, height: 1.6, color: p.t1))),
                                const SizedBox(width: 12),
                                GestureDetector(
                                  onTap: () => showProtoToast(context, '播报：$_result'),
                                  child: Container(
                                    width: 36,
                                    height: 36,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: p.accentSoft,
                                      border: Border.all(color: p.accentLine),
                                    ),
                                    child: ProtoIconWidget('speaker', size: 18, color: p.accent),
                                  ),
                                ),
                              ],
                            ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        _SmallBtn(label: '复制译文', primary: false, p: p, onTap: () {
                          if (_result.isEmpty) {
                            showProtoToast(context, '暂无译文可复制');
                          } else {
                            showProtoToast(context, '已复制到剪贴板');
                          }
                        }),
                      ],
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

class _SmallBtn extends StatelessWidget {
  final String label;
  final bool primary;
  final Palette p;
  final VoidCallback onTap;
  const _SmallBtn({required this.label, required this.primary, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: primary ? p.accent : Tokens.white06,
          border: primary ? null : Border.all(color: p.line2),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: primary ? Colors.white : p.t1)),
      ),
    );
  }
}
