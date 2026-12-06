import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../domain/shot_layout.dart';

/// 叠加位置：归一化包围盒（0~1，相对图片）+ 译文。
class PillSpot {
  final double left, top, width, height;
  final String text;

  const PillSpot({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.text,
  });
}

/// 拍照译文胶囊的统一外观（原型 .over-pill：深色半透明 + 细描边）。
class ShotPill extends StatelessWidget {
  final String text;

  /// 缩略图（历史对比）用的小号样式：字号与内边距等比收一档。
  final bool dense;

  const ShotPill({super.key, required this.text, this.dense = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 14, vertical: dense ? 5 : 9),
      decoration: BoxDecoration(
        color: const Color(0xBD0A0B0D), // rgba(10,11,13,.74)
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
        borderRadius: BorderRadius.circular(dense ? 8 : 12),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: dense ? 9 : 13, color: Colors.white, height: 1.25),
        maxLines: dense ? 2 : 3,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// 把每块译文贴回它在原图上的位置。
///
/// 调用方只需保证本组件铺满**图片实际绘制区域**（`BoxFit.contain` 之后的矩形，
/// 不是外层容器）—— 拿容器尺寸直接铺，四周留白会让胶囊整体偏移。
///
/// ⚠️ **拍照页已不再使用本组件**：实测它会把书页标题整片盖住（四个黑块压在
/// 原文上，用户看不到要翻的是哪一行）。拍照页的译文现在只有「画进图里」一条
/// 路（`renderTranslatedShot`）。这里保留给需要「图上标注」形态的页面，
/// 往照片上叠字之前先想清楚会不会挡住原文。
class ShotPillLayer extends StatelessWidget {
  final List<PillSpot> spots;
  final bool dense;

  const ShotPillLayer({super.key, required this.spots, this.dense = false});

  @override
  Widget build(BuildContext context) {
    if (spots.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, c) {
        final bounds = Rect.fromLTWH(0, 0, c.maxWidth, c.maxHeight);
        if (bounds.width <= 0 || bounds.height <= 0) return const SizedBox.shrink();
        return Stack(
          fit: StackFit.expand,
          children: [
            for (final s in spots)
              Positioned.fill(
                child: CustomSingleChildLayout(
                  delegate: _PillLayout(
                    block: Rect.fromLTWH(
                      s.left * bounds.width,
                      s.top * bounds.height,
                      s.width * bounds.width,
                      s.height * bounds.height,
                    ),
                    bounds: bounds,
                    dense: dense,
                  ),
                  child: ShotPill(text: s.text, dense: dense),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 把胶囊摆在译文块上方（放不下贴下方），并整体限制在图片区域内。
///
/// 用 `CustomSingleChildLayout` 而不是先算后填：胶囊高度取决于译文换行后的
/// 实际行数，拿到 `childSize` 才能算准位置，否则两行的块会压住原文。
class _PillLayout extends SingleChildLayoutDelegate {
  final Rect block;
  final Rect bounds;
  final bool dense;

  const _PillLayout({required this.block, required this.bounds, this.dense = false});

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    // 窄块（单个单词）给一个最小宽度，避免胶囊碎成一条；
    // 长块最多占图片宽度的 82%，超出换行。
    final minW = dense ? 44.0 : 76.0;
    final maxW = math.min(constraints.maxWidth, math.max(block.width, minW));
    return BoxConstraints(
      minWidth: 0,
      maxWidth: math.max(32.0, math.min(maxW, bounds.width * 0.82)),
      minHeight: 0,
      maxHeight: constraints.maxHeight,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    return ShotLayout.pillRect(block: block, pill: childSize, bounds: bounds).topLeft;
  }

  @override
  bool shouldRelayout(_PillLayout oldDelegate) =>
      oldDelegate.block != block || oldDelegate.bounds != bounds || oldDelegate.dense != dense;
}
