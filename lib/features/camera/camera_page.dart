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

/// 高保真原型 s-camera：语种栏 + 拍照预览 + 译文胶囊叠加 + 重拍/保存，1:1 还原。
class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  bool _shot = false;
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    AppNav.registerUnsaved(AppRoutes.camera, () => _shot && !_saved);
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.camera);
    super.dispose();
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.camera);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.camera, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
  }

  /// TC-CM-05：一张照片只生成一条历史；重拍后才作为新记录。
  void _savePhoto() {
    if (!_shot) {
      showProtoToast(context, context.t('toast.shootFirst'));
      return;
    }
    if (_saved) {
      showProtoToast(context, context.t('toast.savedHist'));
      return;
    }
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    // 原型历史时间只显示 HH:MM（L2351-2354）。
    final stamp = '${two(now.hour)}:${two(now.minute)}';
    AppScope.of(context).addHistory(HistoryEntry(
      type: '拍照翻译',
      summary: '拍照翻译 · 中文→English',
      meta: '2 句 · $stamp',
      src: 'No Smoking',
      mt: '禁止吸烟',
      key: 'camera-shot-$stamp',
    ));
    setState(() => _saved = true);
    showProtoToast(context, context.t('toast.savedAlbum'));
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('camera.title'), routeName: AppRoutes.home),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    AnimatedBuilder(
                      animation: AppScope.of(context),
                      builder: (context, _) {
                        final pair = AppScope.of(context).langPair(AppRoutes.camera);
                        return LangBar(
                          src: _langName(pair.$1),
                          tgt: _langName(pair.$2),
                          swappable: false,
                          onTapSrc: () => _pickLang(true),
                          onTapTgt: () => _pickLang(false),
                        );
                      },
                    ),
                    // 原型高度 340，但横屏 390 高需可收缩，避免溢出。
                    Flexible(child: _preview(p: p)),
                    Padding(
                      padding: const EdgeInsets.only(top: 20, bottom: 28),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _ActionBtn(label: context.t('camera.reshoot'), icon: 'camera', primary: false, p: p, onTap: () => setState(() { _shot = false; _saved = false; })),
                          const SizedBox(width: 12),
                          _ActionBtn(label: context.t('camera.save'), icon: 'download', primary: true, p: p, onTap: _savePhoto),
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

  Widget _preview({required Palette p}) {
    return GestureDetector(
      onTap: () => setState(() => _shot = true),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 340),
        child: Container(
          width: double.infinity,
          height: double.infinity,
          decoration: BoxDecoration(border: Border.all(color: p.line), borderRadius: BorderRadius.circular(22)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Image.asset('assets/images/cam-sign.jpg', fit: BoxFit.cover),
              // 原型 .scrim：rgba(0,0,0,.1) -> rgba(0,0,0,.45) 渐变遮罩
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x1A000000), Color(0x73000000)],
                  ),
                ),
              ),
              if (!_shot)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 30),
                    child: Text(
                      context.t('camera.empty'),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: p.t3),
                    ),
                  ),
                )
              else ...[
                // 原型 .over-pill：top 30% 居中 + bottom 24% right 12%
                Align(
                  alignment: const Alignment(0, -0.4),
                  child: _pill(text: 'No Smoking'),
                ),
                Align(
                  alignment: const Alignment(0.76, 0.48),
                  child: _pill(text: '禁止吸烟'),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
  }

  Widget _pill({required String text}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: const Color(0xBD0A0B0D), // rgba(10,11,13,.74)
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(text, style: const TextStyle(fontSize: 13, color: Colors.white)),
    );
  }
}

class _ActionBtn extends StatelessWidget {
  final String label, icon;
  final bool primary;
  final Palette p;
  final VoidCallback onTap;
  const _ActionBtn({required this.label, required this.icon, required this.primary, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        decoration: BoxDecoration(
          color: primary ? p.accent : p.t3.withValues(alpha: 0.06),
          border: primary ? null : Border.all(color: p.line),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            ProtoIconWidget(icon, size: 18, color: primary ? Colors.white : p.t1),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: primary ? Colors.white : p.t1)),
          ],
        ),
      ),
    );
  }
}
