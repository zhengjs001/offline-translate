import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-listen：语种栏 + 气泡列表 + 录音状态机，1:1 还原。
/// 一期录音计时与气泡为桩（状态机在 W4 完善）。
class ListenPage extends StatefulWidget {
  const ListenPage({super.key});

  @override
  State<ListenPage> createState() => _ListenPageState();
}

class _ListenPageState extends State<ListenPage> {
  String _recState = 'idle'; // idle / recording / stopped
  int _seconds = 0;
  Timer? _timer;
  final List<({String src, String mt})> _bubbles = [];

  @override
  void initState() {
    super.initState();
    AppNav.registerUnsaved(AppRoutes.listen, () => _bubbles.isNotEmpty);
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.listen);
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.listen);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.listen, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _recState == 'recording') setState(() => _seconds++);
    });
  }

  void _toggleRecording() {
    setState(() {
      if (_recState == 'idle' || _recState == 'stopped') {
        _recState = 'recording';
        _seconds = 0;
        _startTimer();
      } else {
        _recState = 'stopped';
        _timer?.cancel();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(
              title: context.t('listen.title'),
              routeName: AppRoutes.home,
              showConnBadge: true,
              connected: AppScope.of(context).deviceConnected,
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    AnimatedBuilder(
                      animation: AppScope.of(context),
                      builder: (context, _) {
                        final pair = AppScope.of(context).langPair(AppRoutes.listen);
                        return LangBar(
                          src: _langName(pair.$1),
                          tgt: _langName(pair.$2),
                          swappable: false,
                          onTapSrc: () => _pickLang(true),
                          onTapTgt: () => _pickLang(false),
                        );
                      },
                    ),
                    Expanded(
                      child: _bubbles.isEmpty
                          ? Center(child: Text(context.t('listen.empty'), style: TextStyle(fontSize: 13, color: p.t3)))
                          : ListView.separated(
                              itemCount: _bubbles.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 14),
                              itemBuilder: (_, i) => ChatBubble(
                                src: _bubbles[i].src,
                                mt: _bubbles[i].mt,
                                onSpeak: () => showProtoToast(context, context.t('toast.speak', {'x': _bubbles[i].mt})),
                              ),
                            ),
                    ),
                    _recordBar(p: p),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _recordBar({required Palette p}) {
    Widget micButton() => GestureDetector(
      onTap: () {
        if (_recState == 'stopped') {
          setState(() {
            _bubbles.add((src: '你好，很高兴认识你', mt: 'Hello, nice to meet you.'));
            _recState = 'idle';
          });
        } else {
          _toggleRecording();
        }
      },
      child: Container(
        width: 64,
        height: 64,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: p.accent,
          boxShadow: [BoxShadow(color: p.accent.withValues(alpha: 0.5), blurRadius: 18, offset: const Offset(0, 8))],
        ),
        child: const ProtoIconWidget('mic', size: 26, color: Colors.white),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 28, top: 20),
      child: Column(
        children: [
          if (_recState != 'idle') ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (_recState == 'recording')
                  Container(width: 10, height: 10, decoration: const BoxDecoration(shape: BoxShape.circle, color: Tokens.danger)),
                if (_recState == 'recording') const SizedBox(width: 10),
                Text(
                  _fmt(_seconds),
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, fontFamily: 'monospace'),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          if (_recState == 'recording')
            GestureDetector(
              onTap: () => setState(() {
                _recState = 'stopped';
                _timer?.cancel();
              }),
              child: Text(context.t('listen.stopRec'), style: const TextStyle(fontSize: 14, color: Tokens.danger)),
            )
          else if (_recState == 'idle')
            Column(
              children: [
                micButton(),
                const SizedBox(height: 10),
                Text(context.t('listen.start'), style: TextStyle(fontSize: 11, color: p.t3)),
              ],
            )
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                GestureDetector(
                  onTap: () => setState(() { _recState = 'idle'; _bubbles.clear(); }),
                  child: Text(context.t('listen.resume'), style: const TextStyle(fontSize: 14, color: Colors.grey)),
                ),
                const SizedBox(width: 20),
                micButton(),
                const SizedBox(width: 20),
                GestureDetector(
                  onTap: () => setState(() {
                    _bubbles.add((src: '你好，很高兴认识你', mt: 'Hello, nice to meet you.'));
                    _recState = 'idle';
                  }),
                  child: Text(context.t('listen.done'), style: TextStyle(fontSize: 14, color: p.accent)),
                ),
              ],
            ),
        ],
      ),
    );
  }

  String _fmt(int s) {
    final m = (s ~/ 60).toString().padLeft(2, '0');
    final sec = (s % 60).toString().padLeft(2, '0');
    return '$m:$sec';
  }
}
