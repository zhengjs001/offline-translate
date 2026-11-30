import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import 'proto_icon.dart';

/// 原型 .sec 区块标题：h2 + 可选标签 + 横线 + 右侧型号灰字。
class SecHeader extends StatelessWidget {
  final String title;
  final String? fixedTag;
  final String? chipTag;
  final String? model;
  /// 原型 .sec 默认 margin:22px 2px 12px；局部覆写时传 0 / 其他值。
  final double? marginTop;
  final double? marginBottom;
  const SecHeader({
    super.key,
    required this.title,
    this.fixedTag,
    this.chipTag,
    this.model,
    this.marginTop,
    this.marginBottom,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Padding(
      padding: EdgeInsets.only(
        top: marginTop ?? Tokens.secMarginTop,
        bottom: marginBottom ?? Tokens.secMarginBottom,
        left: 2,
        right: 2,
      ),
      child: Row(
        children: [
          // 原型 .sec h2 不参与压缩；可压缩的是中间横线 .line。
          // 之前 title 用 Flexible + ellipsis，ASR 型号更长时会把标题挤成「语音识别 ...」。
          Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: p.t1)),
          if (fixedTag != null) ...[
            const SizedBox(width: 6),
            _DashedTag(text: fixedTag!, color: p.t3),
          ],
          if (chipTag != null) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(
                border: Border.all(color: p.accentLine),
                color: p.accentSoft,
                borderRadius: BorderRadius.circular(99),
              ),
              child: Text(chipTag!, style: TextStyle(fontSize: 10, color: p.accent)),
            ),
          ],
          const SizedBox(width: 6),
          Expanded(child: Container(height: 1, color: p.line)),
          if (model != null) ...[
            const SizedBox(width: 6),
            // 360dp 真机上 Android 中文字体比浏览器宽，收紧间距 + 8.5px
            // 才能让「Qwen3-ASR 0.6B」整行显示，同时标题保持完整。
            Text(
              model!,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 8.5, color: p.t3),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashedTag extends StatelessWidget {
  final String text;
  final Color color;
  const _DashedTag({required this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Stack(
      alignment: Alignment.center,
      children: [
        // 原型 L413：border:1px dashed var(--line-2)
        Positioned.fill(child: CustomPaint(painter: _DashedOutlinePainter(color: p.line2))),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          child: Text(text, style: TextStyle(fontSize: 10, color: color)),
        ),
      ],
    );
  }
}

/// 用 PathMetric 逐段截取，绘制 1px 虚线圆角边框（Flutter 无原生 dashed Border）。
class _DashedOutlinePainter extends CustomPainter {
  final Color color;
  const _DashedOutlinePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    const dash = 3.0;
    const gap = 3.0;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = color;
    final path = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(99)));
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = distance + dash;
        final end = next > metric.length ? metric.length : next;
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedOutlinePainter old) => old.color != color;
}

/// 原型 .lang-bar：源语种胶囊 + 单向/双向箭头 + 目标语种胶囊。
class LangBar extends StatelessWidget {
  final String src;
  final String tgt;
  final bool swappable;
  final VoidCallback? onTapSrc;
  final VoidCallback? onTapTgt;
  final VoidCallback? onSwap;

  const LangBar({
    super.key,
    required this.src,
    required this.tgt,
    this.swappable = false,
    this.onTapSrc,
    this.onTapTgt,
    this.onSwap,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Padding(
      // 原型 L163：padding:14px 0 18px
      padding: const EdgeInsets.only(top: 14, bottom: 18),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _LangPill(label: src, color: p, onTap: onTapSrc),
          SizedBox(width: 16),
          GestureDetector(
            onTap: swappable ? onSwap : null,
            child: ProtoIconWidget(
              swappable ? 'swap' : 'arrowR',
              size: 20,
              color: p.t2,
            ),
          ),
          const SizedBox(width: 16),
          _LangPill(label: tgt, color: p, onTap: onTapTgt),
        ],
      ),
    );
  }
}

class _LangPill extends StatelessWidget {
  final String label;
  final Palette color;
  final VoidCallback? onTap;
  const _LangPill({required this.label, required this.color, this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        decoration: BoxDecoration(
          color: color.panel2,
          border: Border.all(color: color.line),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: TextStyle(fontSize: 14, color: color.t1)),
            const SizedBox(width: 8),
            ProtoIconWidget('chev', size: 14, color: color.t3),
          ],
        ),
      ),
    );
  }
}

/// 原型 .bubble：同声听译原文/译文气泡 + 喇叭。
class ChatBubble extends StatelessWidget {
  final String src;
  final String mt;
  final VoidCallback? onSpeak;
  const ChatBubble({super.key, required this.src, required this.mt, this.onSpeak});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(src, style: TextStyle(fontSize: 14, height: 1.5, color: p.t1)),
                const SizedBox(height: 7),
                Text(mt, style: TextStyle(fontSize: 13, height: 1.5, color: p.t2)),
              ],
            ),
          ),
          const SizedBox(width: 14),
          GestureDetector(
            onTap: onSpeak,
            child: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: p.accentSoft,
                border: Border.all(color: p.accentLine),
              ),
              child: ProtoIconWidget('speaker', size: 19, color: p.accent),
            ),
          ),
        ],
      ),
    );
  }
}

/// 原型 .pkg-progress / .pkg-meta：资源包下载进度条。
class PkgProgress extends StatelessWidget {
  final double progress; // 0..1
  final String pctText;
  const PkgProgress({super.key, required this.progress, required this.pctText});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        Container(
          height: 6,
          decoration: BoxDecoration(
            color: p.t3.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(99),
          ),
          child: FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: progress.clamp(0.0, 1.0),
            child: Container(decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(99))),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Text(pctText, style: TextStyle(fontSize: 10.5, color: p.t2)),
          ],
        ),
      ],
    );
  }
}

/// 原型 .toast：底部提示。
void showProtoToast(BuildContext context, String message) {
  final overlay = Overlay.of(context);
  final p = Tokens.of(context);
  late OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => Positioned(
      left: 0,
      right: 0,
      bottom: 110,
      child: Center(
        child: Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
            decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(99)),
            child: Text(message, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Colors.white)),
          ),
        ),
      ),
    ),
  );
  overlay.insert(entry);
  Future.delayed(const Duration(milliseconds: 1800), () => entry.remove());
}
