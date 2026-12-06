import 'package:flutter/material.dart';

/// 取景网格：3×3 九宫格。
///
/// 线是**双层**的 —— 先一道深色宽线打底，再压一道细白线：
///
/// 只画白线时，画面亮部（白纸、天花板、灯箱）会把线吃干净。拍照翻译恰恰
/// 十有八九是「白纸占满画面」，那种场景下纯白网格等于没开 —— 用户看到的
/// 还是一张白纸加几行字。深色底让线在亮部有轮廓，白线让它在暗部仍然显形，
/// 两头都不丢。
///
/// 网格不带任何状态（开关、透明度都固定）：这个 App 的拍照场景永远是对着
/// 文字，网格只有好处；多一个开关就多一处「我关了但忘了」的困惑。
class CameraGridPainter extends CustomPainter {
  const CameraGridPainter();

  /// 深色打底。0x48 ≈ 28% 黑，够在白纸上压出轮廓，又不至于把画面弄脏。
  static const Color _halo = Color(0x48000000);

  /// 白色主线。0xBA ≈ 73% 白，暗部清楚，亮部也不至于过曝成一片。
  static const Color _line = Color(0xBAFFFFFF);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final halo = Paint()
      ..color = _halo
      ..strokeWidth = 2.4
      ..style = PaintingStyle.stroke;
    final line = Paint()
      ..color = _line
      ..strokeWidth = 1.1
      ..style = PaintingStyle.stroke;

    void edge(Offset a, Offset b) {
      canvas.drawLine(a, b, halo);
      canvas.drawLine(a, b, line);
    }

    for (final i in const [1, 2]) {
      final x = size.width * i / 3;
      final y = size.height * i / 3;
      edge(Offset(x, 0), Offset(x, size.height));
      edge(Offset(0, y), Offset(size.width, y));
    }
  }

  /// 颜色和线宽都是常量，永远不需要重画。
  @override
  bool shouldRepaint(CameraGridPainter oldDelegate) => false;
}

/// 铺满父约束的网格层。放在 `Positioned.fill` 里即可，不参与布局、不接管手势。
class CameraGrid extends StatelessWidget {
  const CameraGrid({super.key});

  @override
  Widget build(BuildContext context) {
    return const IgnorePointer(
      child: CustomPaint(painter: CameraGridPainter()),
    );
  }
}
