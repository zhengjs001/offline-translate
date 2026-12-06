import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 「看原图 / 看译文」的双图叠加层。
///
/// 为什么不用 `AnimatedCrossFade`：
/// 那个组件是**交替挂载**两个 child 的 —— 先显示译文图，原图那张要等第一次
/// 切换时才塞进树里，于是那一刻必须先解码，解码完成前那一帧是空白的，看起来
/// 就是「点一次闪一下」。光靠 `gaplessPlayback` 救不了，它只对**同一个**
/// provider 的连续帧生效，这里两张图的 provider 本来就不同。
///
/// 这里的做法是两张图**一开始就同时挂载**：原图铺在底层（恒不透明），译文图
/// 叠在上层，切换只改上层的 opacity。于是任何时刻画面里**至少有一张完整的图**，
/// 不存在「两张都不可见」的中间帧 —— 这才是真正的不闪。
///
/// 代价是两张位图常驻内存。这个场景里它们本来就已经都在（原图字节与译文
/// 位图），并没有多出一份解码结果；译文侧直接用已经合成好的 `ui.Image`，
/// 不必再让 `Image.memory` 去解一次 PNG。
class CameraFlip extends StatelessWidget {
  const CameraFlip({
    super.key,
    required this.origin,
    required this.translated,
    required this.showOrigin,
    this.duration = const Duration(milliseconds: 120),
  });

  /// 原图字节。
  final Uint8List origin;

  /// 译文整图（原地替换后的合成结果，尺寸与 [origin] 完全相同）。
  ///
  /// 用 `ui.Image` 而不是字节：这张图是渲染阶段直接产出的位图，编码成 PNG
  /// 再解回来纯属绕一圈（一张 2048×2896 要 1.8 秒编码 + 一次全图解码）。
  final ui.Image translated;

  /// true = 显示原图（译文层淡出）。
  final bool showOrigin;

  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        // 底层恒显：切换过程中它一直在，所以永远不会出现白帧。
        Image.memory(
          origin,
          // 铺满而不是 contain：contain 会在竖图两侧留出白边，拍完的照片
          // 比取景时小一圈，用户会觉得"拍到的和看到的不一样"。
          fit: BoxFit.cover,
          gaplessPlayback: true,
          key: const Key('camera-origin'),
        ),
        AnimatedOpacity(
          opacity: showOrigin ? 0 : 1,
          duration: duration,
          curve: Curves.easeOut,
          child: RawImage(
            image: translated,
            // 必须和底层同一口径，否则两张图缩放不一致，切译文时会"跳"。
            fit: BoxFit.cover,
            key: const Key('camera-translated'),
          ),
        ),
      ],
    );
  }
}
