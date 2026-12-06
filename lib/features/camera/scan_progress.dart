import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 识别中盖在照片上的「自上而下扫描」动效。
///
/// 为什么不是转圈：拍照翻译在这个页面里是一次**对图片的加工**（擦掉原文、
/// 写回译文），转圈太抽象，用户看不出 App 在干什么。一条从上往下扫的线
/// 直接对应"正在逐行处理这张图"，而且结束后译图就在原位淡入，动作是连续的。
///
/// 线型（用户逐条定过的）：
/// - **白线为体**（1.6dp）+ 上下各 1dp 半透明黑描边：浅色书页上纯白线几乎
///   读不出来（纸 252 vs 线 255），描边是它的轮廓；
/// - **品牌绿柔光**（峰值 alpha 70/255）：向上 72dp 二次衰减，向下 16dp 短余晖。
///   绿光是"光带"的来源，浓度刻意压得很克制 —— 加载动效不该抢正文。
///
/// 节奏：延迟 250ms 再出现（识别很快时一闪而过更难看），匀速无限循环，
/// 单程 1.2s；结束 180ms 淡出，与译图 120ms 淡入重叠衔接。
/// 拍照页的照片是 `cover` 铺满整框的，所以现在扫的就是整个框；`imageSize`
/// 只留给「照片按 contain 居中、两侧有留白」的用法（传了才裁到照片矩形）。
/// 扫描区整块压暗 6% 给白线垫底。
class ScanProgress extends StatefulWidget {
  const ScanProgress({
    super.key,
    required this.active,
    this.imageSize,
    this.color = const Color(0xFF60E4B6),
    this.sweep = const Duration(milliseconds: 1200),
    this.delay = const Duration(milliseconds: 250),
    this.fade = const Duration(milliseconds: 180),
  });

  /// 是否正在识别。由 true 变 false 时淡出，淡出结束才真正停掉动画。
  final bool active;

  /// 照片像素尺寸。null（默认）表示铺满整个框 —— 拍照页现在就是这种。
  ///
  /// 传进来才能把扫描线限制在照片真正占的那块矩形里：竖图在框里左右留白，
  /// 线如果横穿留白，看起来像在扫"相框"而不是扫"照片"。
  final Size? imageSize;

  /// 柔光色。默认品牌绿。
  final Color color;

  final Duration sweep;
  final Duration delay;
  final Duration fade;

  @override
  State<ScanProgress> createState() => _ScanProgressState();
}

class _ScanProgressState extends State<ScanProgress> with SingleTickerProviderStateMixin {
  late final AnimationController _sweep =
      AnimationController(vsync: this, duration: widget.sweep);

  /// 延迟出现用的定时器（不是 Future.delayed：那个取消不掉）。
  Timer? _delayTimer;

  /// 淡出结束后停动画的定时器。
  Timer? _fadeTimer;

  /// 是否已进入显示态（`AnimatedOpacity` 的目标值）。
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    if (widget.active) _show();
  }

  @override
  void didUpdateWidget(ScanProgress old) {
    super.didUpdateWidget(old);
    if (widget.active == old.active) return;
    if (widget.active) {
      _show();
    } else {
      _hide();
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _fadeTimer?.cancel();
    _sweep.dispose();
    super.dispose();
  }

  void _show() {
    _delayTimer?.cancel();
    _fadeTimer?.cancel();
    _delayTimer = Timer(widget.delay, () {
      if (!mounted || !widget.active) return;
      // repeat() 恒从顶部起扫：中断后重新进来不会接着上次的位置往下走。
      _sweep.repeat();
      setState(() => _visible = true);
    });
  }

  void _hide() {
    _delayTimer?.cancel();
    _delayTimer = null;
    if (!_visible) {
      // 还没露面就已经结束了（识别特别快）：动画压根没启动，直接归位。
      _sweep.stop();
      _sweep.value = 0;
      return;
    }
    setState(() => _visible = false);
    _fadeTimer?.cancel();
    // 淡出期间线还在走，停早了会看到线"卡住"再消失。
    _fadeTimer = Timer(widget.fade, () {
      if (mounted) _sweep.stop();
    });
  }

  /// 照片在本框内的实际绘制矩形（`BoxFit.contain` 口径）。
  Rect _photoRect(Size box) {
    final s = widget.imageSize;
    if (s == null || s.width <= 0 || s.height <= 0) return Offset.zero & box;
    final k = math.min(box.width / s.width, box.height / s.height);
    final w = s.width * k;
    final h = s.height * k;
    return Rect.fromLTWH((box.width - w) / 2, (box.height - h) / 2, w, h);
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, c) {
          final box = Size(c.maxWidth, c.maxHeight);
          final rect = _photoRect(box);
          if (rect.width <= 0 || rect.height <= 0) return const SizedBox.shrink();
          return Stack(
            children: [
              Positioned.fromRect(
                rect: rect,
                child: ClipRect(
                  // 锚点：布局测试靠它量「扫描层是否只盖住照片」。
                  key: const Key('scan-layer'),
                  child: AnimatedOpacity(
                    opacity: _visible ? 1 : 0,
                    duration: widget.fade,
                    // _visible=false 时 RenderOpacity 直接跳过绘制，动画也已
                    // 停掉，留在树里不花算力 —— 但淡出必须留在树里才看得见。
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        // 整图压暗 6%：白线在浅色纸上需要一点底，深色照片上
                        // 也看不出变化。
                        const ColoredBox(color: Color(0x0F000000)),
                        CustomPaint(
                          painter: _ScanPainter(t: _sweep, color: widget.color),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 扫描线画法。`repaint` 直接挂动画：不必每帧重建 widget。
class _ScanPainter extends CustomPainter {
  _ScanPainter({required this.t, required this.color}) : super(repaint: t);

  final Animation<double> t;
  final Color color;

  /// 柔光峰值透明度：70/255 ≈ 0.275（用户定版的那一档）。
  static const double _peak = 70 / 255;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    // 两端内缩 1.5%：线贴到照片最上/最下沿时，读起来像给图加了一条边框。
    final inset = h * 0.015;
    final y = inset + (h - 2 * inset) * t.value.clamp(0.0, 1.0);

    // 照片很矮时按比例收，避免光带吃掉半张图。
    final glowH = math.min(72.0, h * 0.30);
    final tailH = math.min(16.0, h * 0.05);

    // 1) 向上的绿柔光：二次衰减用多段 stop 逼近，一次 drawRect 画完。
    final glow = Rect.fromLTRB(0, y - glowH, w, y);
    canvas.drawRect(
      glow,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(0, glow.top),
          Offset(0, y),
          [
            for (var i = 0; i <= 6; i++)
              color.withValues(alpha: _peak * math.pow(i / 6, 2.2).toDouble()),
          ],
          [for (var i = 0; i <= 6; i++) i / 6],
        ),
    );

    // 2) 向下的短余晖：线扫过之后留一点尾巴，方向感更明确。
    canvas.drawRect(
      Rect.fromLTRB(0, y, w, y + tailH),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(0, y),
          Offset(0, y + tailH),
          [color.withValues(alpha: _peak * 0.4), color.withValues(alpha: 0)],
        ),
    );

    // 3) 描边：两层，外层柔内层硬，线在浅纸上才有边界。
    void edge(double width, double alpha) {
      canvas.drawLine(
        Offset(0, y),
        Offset(w, y),
        Paint()
          ..color = Colors.black.withValues(alpha: alpha)
          ..strokeWidth = width
          ..strokeCap = StrokeCap.butt,
      );
    }

    edge(5.6, 0.16);
    edge(3.4, 0.42);

    // 4) 白线本体。压在描边中央，上下各留约 1dp 黑。
    canvas.drawLine(
      Offset(0, y),
      Offset(w, y),
      Paint()
        ..color = Colors.white
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.butt,
    );
  }

  @override
  bool shouldRepaint(_ScanPainter old) =>
      old.color != color || old.t != t;
}
