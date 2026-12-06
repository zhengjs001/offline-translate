import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Color, Rect, Size;

import '../engine/translator_engine.dart' show OcrBlock;

/// 拍照译文叠加的几何换算（W11 真机校准）。
///
/// 关键点：预览用的是 `BoxFit.contain` —— 图片不会铺满容器，两侧（或上下）
/// 会留白。直接把归一化包围盒乘以容器尺寸，会系统性偏移，留白越多偏得越多，
/// 这就是「换个机型胶囊就飘走了」的根因。所有换算都必须基于**图片实际绘制矩形**。
///
/// 本类只做纯数学，不碰 Widget，便于单测覆盖各种长宽比。
class ShotLayout {
  const ShotLayout._();

  /// `BoxFit.contain` 下，[image] 在 [box] 内的实际绘制矩形（居中，四周留白）。
  ///
  /// 任一维度非正时返回 [Rect.zero]，调用方据此跳过叠加。
  static Rect containRect({required Size image, required Size box}) {
    if (image.width <= 0 || image.height <= 0 || box.width <= 0 || box.height <= 0) {
      return Rect.zero;
    }
    final scale = math.min(box.width / image.width, box.height / image.height);
    final w = image.width * scale;
    final h = image.height * scale;
    return Rect.fromLTWH((box.width - w) / 2, (box.height - h) / 2, w, h);
  }

  /// 归一化包围盒（0~1，相对原图）→ 容器坐标系矩形。
  static Rect blockRect({
    required double left,
    required double top,
    required double width,
    required double height,
    required Rect imageRect,
  }) {
    return Rect.fromLTWH(
      imageRect.left + left * imageRect.width,
      imageRect.top + top * imageRect.height,
      width * imageRect.width,
      height * imageRect.height,
    );
  }

  /// 把胶囊贴在块的上方；上方放不下就贴下方；两边都放不下就压在块内顶部。
  ///
  /// 最终整体 clamp 在 [bounds] 内 —— 靠近边缘的块不会把胶囊推出可视区。
  static Rect pillRect({
    required Rect block,
    required Size pill,
    required Rect bounds,
    double gap = 2,
  }) {
    if (pill.width <= 0 || pill.height <= 0 || bounds.width <= 0 || bounds.height <= 0) {
      return Rect.zero;
    }
    var x = block.center.dx - pill.width / 2;
    var y = block.top - pill.height - gap;
    if (y < bounds.top) {
      // 上方不够：改贴块下方（译文条在原文下面，阅读顺序更自然）。
      y = block.bottom + gap;
    }
    if (y + pill.height > bounds.bottom) {
      // 下方也不够：压在块内顶部，优先保证可见。
      y = block.top;
    }
    x = x.clamp(bounds.left, math.max(bounds.left, bounds.right - pill.width));
    y = y.clamp(bounds.top, math.max(bounds.top, bounds.bottom - pill.height));
    return Rect.fromLTWH(x, y, pill.width, pill.height);
  }

  /// 选出值得叠加译文的块。
  ///
  /// 过滤空串与过小的块（噪点、单个标点），最多取 [max] 个 —— 满屏胶囊既看不清
  /// 也拖慢渲染。超过上限时按面积取最大的几个，但返回时**保持原顺序**，
  /// 这样上下文的阅读顺序不会乱。
  /// 译文在替换区域里的字号：先按区域短边给基准，再按「放不放得下」收一档。
  ///
  /// 横排看区域高、竖排看区域宽；返回像素尺寸，渲染器按图片原始像素直接用。
  ///
  /// 旧实现只按「一行能塞几个字」硬缩（`size * capacity / n`），一句 12 字的
  /// 中文翻成 60 多个字符的英文时，字号被压到原文的 1/3，几乎不可读。现在的
  /// 做法是**允许折行**，用高度预算反过来定字号：从原文那档开始往下试，取第
  /// 一个「该字号下折出来的行数放得进区域高度」的尺寸，并设 45% 的下限兜底
  /// （再小就没有阅读价值，宁可让渲染器截断）。
  static double fontSizeFor({
    required Size area,
    required bool vertical,
    required int charCount,
  }) {
    final n = math.max(1, charCount);

    if (vertical) {
      // 竖排：每列一个字，字宽定列宽；列数 × 每列字数才是容量，面积开方缩。
      //
      // 字号必须**同时**受高度约束。只按宽度取会让「宽而扁」的框炸成 120px
      // 巨字（宽 600 → 0.72*600 = 432 → clamp 120），一列一个字往下排，
      // 结果是一排稀稀拉拉的散字 —— 红底招牌那张就是这么烂的。
      var size = math.min(area.width * 0.72, area.height * 0.92).clamp(8.0, 120.0);
      final rows = math.max(1.0, area.height / (size * 1.08));
      final cols = math.max(1.0, area.width / (size * 1.12));
      final capacity = rows * cols;
      if (capacity < n) size = size * math.sqrt(capacity / n);
      return size.clamp(8.0, 120.0);
    }

    final maxSize = (area.height * 0.78).clamp(9.0, 120.0);
    // 下限只是防「缩到看不见」。这个值不能大：撑大就排成一行、剩下全被省略号
    // 吃掉，等于丢内容；也不能跟着区域高度长，否则区域越矮越往下溢出
    // （h=200 的框里塞 80 个字符时，0.25h=50 会让内容撑到 325）。
    final floorSize = math.min(12.0, area.height * 0.5).clamp(6.0, 120.0);
    var size = maxSize;
    for (var i = 0; i < 24; i++) {
      // 0.62 是西文平均字宽 / 字号的保守比例，估少了会低估行数、进而溢出。
      final perLine = math.max(1.0, area.width / (size * 0.62));
      final lines = (n / perLine).ceil();
      // 单行时行距不该按 1.3 倍算：那只是行与行之间的间距，单行占的高度约等于
      // 字身本身，按 1.3 算会把本来放得下的短译文白缩 12%。
      final need = lines == 1 ? size * 1.05 : lines * size * 1.30;
      if (need <= area.height) break;
      if (size <= floorSize) break;
      size = math.max(floorSize, size * 0.88);
    }
    return size.clamp(6.0, 120.0);
  }

  /// 实际排版方向（0/90/180/270）：把 OCR 的角点判断用**框的形状**兜一次底。
  ///
  /// ML Kit 的 cornerPoints 并不保证 P0→P1 一定是文字走向 —— 同一张图上会
  /// 出现个别块被判成竖排（红底招牌那张：横排的「直租热线」「159-9964-6980」
  /// 全被判成竖排）。而一旦把宽而扁的横排块按竖排画，就是「一个字一列、
  /// 列从右往左」：字被打散、顺序倒过来，看起来像乱码。
  ///
  /// 竖排文字必然是**高瘦**的（水杯上竖着印的 KEEP CROWING，框 95×855）。
  /// 所以「竖排必须高 > 宽 × 1.15」这条物理约束可以无条件兜住误判，真竖排
  /// 一点不受影响。
  static int effectiveAngle({required Size area, required int angle}) {
    final turns = (((angle ~/ 90) % 4) + 4) % 4;
    if (turns != 1 && turns != 3) return turns * 90;
    if (area.height <= area.width * 1.15) return 0;
    return turns * 90;
  }

  /// 竖排逐字布局：一列 [maxRows] 个字，列与列从右往左排。
  ///
  /// 用户明确要求「EXIT 从上往下一个字母一行」，所以先把文本切成竖列，
  /// 每列内部按阅读顺序从上到下；270° 时调用方把每列反转成从下往上。
  static List<String> verticalColumns(String text, int maxRows) {
    final chars = text.split('');
    if (chars.isEmpty || maxRows <= 0) return const [];
    final cols = <String>[];
    for (var i = 0; i < chars.length; i += maxRows) {
      cols.add(chars.sublist(i, math.min(i + maxRows, chars.length)).join());
    }
    return cols;
  }

  /// 从 RGBA 像素里采样译文字色：取与背景反差最大的那一端像素。
  ///
  /// 旧实现取「最亮 / 最暗 1/7 的**中位数**」，真机上白字被画成 #B3B3B3（179）：
  /// 1/7 这个分位太靠里，把抗锯齿边缘和深色背景一起平均了，字形核心其实在
  /// 最亮的 1%（实测 251）。而且极性靠「外围中位数亮不亮」判断，蓝底反光一多
  /// 就会判反。
  ///
  /// 现在的做法：
  /// 1. 内部按亮度排序，取两端各 2% 的**均值**（更贴近字形核心）；
  /// 2. 谁的亮度离外围背景更远，谁就是字色（同时也就定了极性）；
  /// 3. 近中性色（max-min ≤ 48）直接给纯白 / 纯黑 —— 原图白字就该是 255，
  ///    残余色偏是背景反光带进来的，不该跟着搬到译文上；
  /// 4. 真彩色（如橙色字）保留色相，只在反差不足时提亮 / 压暗。
  static Color textColorFromRgba(Uint8List rgba, int width, int height, Rect rect) {
    double lumAt(int x, int y) {
      final i = (y * width + x) * 4;
      return 0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2];
    }

    final x0 = math.max(0, rect.left.floor());
    final y0 = math.max(0, rect.top.floor());
    final x1 = math.min(width - 1, rect.right.ceil());
    final y1 = math.min(height - 1, rect.bottom.ceil());
    if (x1 <= x0 || y1 <= y0) return const Color(0xFF111111);

    final ring = <double>[];
    for (var y = math.max(0, y0 - 2); y <= math.min(height - 1, y1 + 2); y += 2) {
      for (var x = math.max(0, x0 - 2); x <= math.min(width - 1, x1 + 2); x += 2) {
        if (x >= x0 && x <= x1 && y >= y0 && y <= y1) continue;
        ring.add(lumAt(x, y));
      }
    }
    if (ring.isEmpty) return const Color(0xFF111111);
    ring.sort();
    final bgLum = ring[ring.length ~/ 2];

    // 内部样本：亮度 + 原色（彩色字要保色相，不能只留灰度）。
    final inside = <_ColorSample>[];
    for (var y = y0; y <= y1; y += 2) {
      for (var x = x0; x <= x1; x += 2) {
        final i = (y * width + x) * 4;
        inside.add(_ColorSample(
          lumAt(x, y),
          rgba[i].toDouble(),
          rgba[i + 1].toDouble(),
          rgba[i + 2].toDouble(),
        ));
      }
    }
    if (inside.isEmpty) return const Color(0xFF111111);
    inside.sort((a, b) => a.lum.compareTo(b.lum));

    final k = math.max(1, inside.length ~/ 50); // 两端各 2%
    final lo = _ColorSample.mean(inside.take(k));
    final hi = _ColorSample.mean(inside.skip(math.max(0, inside.length - k)));

    // 评论极性：离背景更远的那一端才是字色。
    // 退化情形（包围盒正好只盖住文字，内部同色）两端相等，此时靠「比背景亮
    // 还是暗」来定 —— 否则白底黑字会被判成亮字。
    final chosen = (hi.lum - bgLum).abs() >= (lo.lum - bgLum).abs() ? hi : lo;
    final bright = chosen.lum >= bgLum;

    final maxC = math.max(chosen.r, math.max(chosen.g, chosen.b));
    final minC = math.min(chosen.r, math.min(chosen.g, chosen.b));
    if (maxC - minC <= 48) {
      // 近中性：原文就是白字 / 黑字，残余色偏是背景反光带进来的，直接给纯色。
      return bright ? const Color(0xFFFFFFFF) : const Color(0xFF000000);
    }

    // 真彩色：保留色相；反差不够时按比例提亮 / 压暗（0.4~1.8 倍，避免过曝）。
    final target = (bright ? bgLum + 90 : bgLum - 90).clamp(0.0, 255.0);
    final s = (target / math.max(1.0, chosen.lum)).clamp(0.4, 1.8);
    final r = (chosen.r * s).clamp(0.0, 255.0);
    final g = (chosen.g * s).clamp(0.0, 255.0);
    final b = (chosen.b * s).clamp(0.0, 255.0);
    final l = chosen.lum * s;
    if ((l - bgLum).abs() < 40) {
      return bright ? const Color(0xFFFFFFFF) : const Color(0xFF000000);
    }
    return Color.fromARGB(255, r.round(), g.round(), b.round());
  }

  static List<OcrBlock> pickBlocks(
    List<OcrBlock> blocks, {
    int max = 6,
    double minArea = 0.003,
  }) {
    final cand = blocks
        .where((b) => b.text.trim().isNotEmpty && b.width * b.height >= minArea)
        .toList();
    if (cand.length <= max) return cand;
    final byArea = [...cand]..sort((a, b) {
        final sa = a.width * a.height;
        final sb = b.width * b.height;
        return sb.compareTo(sa);
      });
    final keep = byArea.take(max).toSet();
    return cand.where(keep.contains).toList();
  }
}

/// 取色样本：亮度 + 原色。彩色字要保色相，不能只留灰度。
class _ColorSample {
  const _ColorSample(this.lum, this.r, this.g, this.b);

  final double lum;
  final double r;
  final double g;
  final double b;

  static _ColorSample mean(Iterable<_ColorSample> list) {
    var n = 0;
    var lum = 0.0, r = 0.0, g = 0.0, b = 0.0;
    for (final s in list) {
      n++;
      lum += s.lum;
      r += s.r;
      g += s.g;
      b += s.b;
    }
    if (n == 0) return const _ColorSample(0, 0, 0, 0);
    return _ColorSample(lum / n, r / n, g / n, b / n);
  }
}
