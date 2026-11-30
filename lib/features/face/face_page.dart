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

/// 高保真原型 s-face：双向语种栏 + 双列对话气泡 + 左右双麦克风，1:1 还原。
class FacePage extends StatefulWidget {
  const FacePage({super.key});

  @override
  State<FacePage> createState() => _FacePageState();
}

class _FacePageState extends State<FacePage> {
  // 原型 L2289：首屏 faceRows = []；松开已激活侧才追加一条样例。
  static const samples = {
    'left': (right: false, src: '请问洗手间在哪里？', mt: 'Where is the restroom?'),
    'right': (right: true, src: 'The restroom is around the corner.', mt: '洗手间就在拐角处。'),
  };
  final List<({bool right, String src, String mt})> _rows = [];
  String? _activeSide; // left / right

  @override
  void initState() {
    super.initState();
    // 原型 hasUnsaved()：faceRows.length > 0。
    AppNav.registerUnsaved(AppRoutes.face, () => _rows.isNotEmpty);
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.face);
    super.dispose();
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.face);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.face, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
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
              title: context.t('face.title'),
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
                        final pair = AppScope.of(context).langPair(AppRoutes.face);
                        return LangBar(
                          src: _langName(pair.$1),
                          tgt: _langName(pair.$2),
                          swappable: true,
                          onTapSrc: () => _pickLang(true),
                          onTapTgt: () => _pickLang(false),
                          onSwap: () {
                            final s = AppScope.of(context);
                            final cur = s.langPair(AppRoutes.face);
                            s.setLang(AppRoutes.face, src: cur.$2, tgt: cur.$1);
                          },
                        );
                      },
                    ),
                    Expanded(
                      child: _rows.isEmpty
                          ? Center(
                              child: Text(
                                context.t('face.empty'),
                                style: TextStyle(fontSize: 13, color: p.t3),
                              ),
                            )
                          : ListView.separated(
                              itemCount: _rows.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 18),
                              itemBuilder: (_, i) => _faceRow(row: _rows[i], p: p),
                            ),
                    ),
                    _faceCta(p: p),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _faceRow({required ({bool right, String src, String mt}) row, required Palette p}) {
    return Row(
      mainAxisAlignment: row.right ? MainAxisAlignment.end : MainAxisAlignment.start,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!row.right) ...[
          // 原型 L2297 / L2299：气泡外侧统一为 speaker。
          _sideDot(icon: 'speaker', p: p),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: p.card,
              border: Border.all(color: p.line),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(row.src, style: TextStyle(fontSize: 14, height: 1.5, color: p.t1)),
                const SizedBox(height: 5),
                Text(row.mt, style: TextStyle(fontSize: 12.5, height: 1.45, color: p.t2)),
              ],
            ),
          ),
        ),
        if (row.right) ...[
          const SizedBox(width: 10),
          _sideDot(icon: 'speaker', p: p),
        ],
      ],
    );
  }

  Widget _sideDot({required String icon, required Palette p}) {
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: p.accentSoft,
        border: Border.all(color: p.accentLine),
      ),
      child: ProtoIconWidget(icon, size: 18, color: p.accent),
    );
  }

  Widget _faceCta({required Palette p}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 28, top: 20),
      child: Row(
        children: [
          Expanded(child: _micBtn(label: context.t('face.left'), side: 'left', p: p)),
          const SizedBox(width: 14),
          Expanded(child: _micBtn(label: context.t('face.right'), side: 'right', p: p)),
        ],
      ),
    );
  }

  Widget _micBtn({required String label, required String side, required Palette p}) {
    final on = _activeSide == side;
    return GestureDetector(
      onTap: () => setState(() {
        // 原型 toggleFace L2316-2326：松开已激活侧时追加一条样例。
        if (on) {
          _rows.add(samples[side]!);
          _activeSide = null;
        } else {
          _activeSide = side;
        }
      }),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 10),
        decoration: BoxDecoration(
          color: on ? p.accentSoft : p.card,
          border: Border.all(color: on ? p.accentLine : p.line),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          children: [
            // 原型 .face-mic：未激活显示 mic-ic（--accent），激活态
            // .on .mic-ic{display:none} + .on .waves{display:flex} → 5 根深灰柱状波形。
            SizedBox(
              height: 24,
              child: on ? _waves(p: p) : ProtoIconWidget('mic', size: 24, color: p.accent),
            ),
            const SizedBox(height: 8),
            // 原型 .face-mic span{color:var(--t2)}：文字始终 t2，不随激活态变红。
            Text(label, style: TextStyle(fontSize: 11.5, color: p.t2)),
          ],
        ),
      ),
    );
  }

  /// 原型 .waves：5 根圆角竖柱，宽 3px、gap 3px、高 10/18/14/20/10、色 currentColor。
  Widget _waves({required Palette p}) {
    const List<double> heights = [10, 18, 14, 20, 10];
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (final h in heights)
          Container(
            width: 3,
            height: h,
            margin: const EdgeInsets.symmetric(horizontal: 1.5),
            decoration: BoxDecoration(color: p.t2, borderRadius: BorderRadius.circular(2)),
          ),
      ],
    );
  }
}
