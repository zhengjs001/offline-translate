import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'pipeline_a.dart' show ShotBlock;
import 'shot_layout.dart' show ShotLayout;

/// 仅测试/导出脚本使用：显式指定译文用的字体家族。
///
/// 生产路径保持 null —— 此时 ParagraphStyle 不带 fontFamily，跟随平台默认字体，
/// 与改动前完全一致。`flutter test` 环境没有系统字体，不指定就只能渲染成方块，
/// 所以离线导出真实效果图时必须由脚本先 FontLoader 再把它设成对应家族名。
String? debugRenderFontFamily;

/// 把逐块译文**原地替换**回图片（W11 修订版）。
///
/// 旧实现是「深色胶囊浮在文字块上方」；这里改成抹掉原文、在原来的位置写上
/// 译文：背景取邻近纹理（纯色兜底），字色从原图采样，字号按区域自适应，
/// 走向按 cornerPoints 推出的角度决定（竖排逐字从上往下写）。
///
/// 输出 PNG 字节；失败返回 null，调用方保留原图 + 旧胶囊作为降级。
Future<Uint8List?> renderTranslatedShot({
  required Uint8List bytes,
  required List<ShotBlock> blocks,
}) async {
  final paintable = blocks.where(_needsRedraw).toList();
  if (paintable.isEmpty) return null;

  ui.Image? image;
  ui.Image? patchedImage;
  ui.Image? result;
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    image = frame.image;
    final w = image.width;
    final h = image.height;
    if (w <= 0 || h <= 0) return null;

    final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (raw == null) return null;
    final pixels = raw.buffer.asUint8List(raw.offsetInBytes, raw.lengthInBytes);

    final allRects = [
      for (final b in paintable) _pixelRect(b, w, h),
    ];
    // 绘制框按需向下扩，擦除仍只用原文实际占住的范围（扩展出来的是背景，
    // 本来就没有字要擦）。
    final drawRects = _expandDown(allRects, [for (final b in paintable) b.mt!.trim()], h);

    // 背景还原直接改像素，避开 ImageShader 的坐标系歧义；原文先被邻域纹理覆盖。
    final patched = Uint8List.fromList(pixels);
    for (var i = 0; i < paintable.length; i++) {
      _restoreBackgroundPixels(
        patched,
        original: pixels,
        rect: allRects[i],
        imageW: w,
        imageH: h,
      );
    }
    final decoded = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      patched, w, h, ui.PixelFormat.rgba8888, decoded.complete,
    );
    patchedImage = await decoded.future;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImage(patchedImage, ui.Offset.zero, ui.Paint());

    for (var i = 0; i < paintable.length; i++) {
      final b = paintable[i];
      _drawTranslation(
        canvas,
        text: b.mt!.trim(),
        rect: drawRects[i],
        angle: b.angle,
        rtl: b.rtl,
        color: ShotLayout.textColorFromRgba(pixels, w, h, allRects[i]),
      );
    }

    final picture = recorder.endRecording();
    result = await picture.toImage(w, h);
    final encoded = await result.toByteData(format: ui.ImageByteFormat.png);
    if (encoded == null) return null;
    return encoded.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes);
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    patchedImage?.dispose();
    result?.dispose();
  }
}

/// 这一块要不要重画。
///
/// 译文和原文一样（电话号码、日期、纯数字、MT 原样返回的品牌名）时一律跳过：
/// 把原文擦掉再原样写一遍，等于白扔原图的字体、描边和质感，还要冒溢出/错位的
/// 风险 —— 招牌上那串 159-9964-6980 就是这么被换掉字形的。
bool _needsRedraw(ShotBlock b) {
  final mt = (b.mt ?? '').trim();
  if (mt.isEmpty) return false;
  final src = b.src.trim();
  String norm(String s) => s.replaceAll(RegExp(r'\s+'), '').toLowerCase();
  if (norm(mt) == norm(src)) return false;
  // 电话/日期/门牌这类整块只有数字和分隔符的，翻过去还是它，重绘只会把原图的
  // 字形、字重、字距全换成系统字体。招牌上那串 159-9964-6980 尤其明显。
  if (src.length >= 4 && src.replaceAll(RegExp(r'[\d\s\-+()/.:,（）]'), '').isEmpty) {
    return false;
  }
  return true;
}

ui.Rect _pixelRect(ShotBlock b, int w, int h) {  final left = (b.left * w).floor().clamp(0, w);
  final top = (b.top * h).floor().clamp(0, h);
  final right = ((b.left + b.width) * w).ceil().clamp(left + 1, w);
  final bottom = ((b.top + b.height) * h).ceil().clamp(top + 1, h);
  return ui.Rect.fromLTWH(left.toDouble(), top.toDouble(), (right - left).toDouble(), (bottom - top).toDouble());
}

/// 给绘制用的矩形按需向下扩一圈空白。
///
/// 译文字数普遍比原文多得多（一句 12 字的中文 → 60 多个字符的英文），死守
/// 原文那条窄条只有两种结局：字号被压到看不清，或者溢出糊到下一行上。这里
/// 允许借用块下方的空白：最多扩到原高度的一倍，且不越过下一个文字块的上沿
/// （留 4px 安全边距），所以不会盖住邻居。
///
/// 只有「按原框单行放不下」的块才扩 —— 日期、编号这类短文本本来一行就够，
/// 硬扩会让字号跟着算大、位置也往下飘。
List<ui.Rect> _expandDown(List<ui.Rect> rects, List<String> texts, int imageH) {
  final out = <ui.Rect>[];
  for (var i = 0; i < rects.length; i++) {
    final r = rects[i];
    final perLine = r.width / math.max(1.0, r.height * 0.78 * 0.62);
    if ((texts[i].length / perLine).ceil() <= 1) {
      out.add(r);
      continue;
    }
    var limit = imageH.toDouble();
    for (var j = 0; j < rects.length; j++) {
      if (i == j) continue;
      final o = rects[j];
      if (o.top >= r.bottom - 2 && o.top < limit) limit = o.top;
    }
    final room = (limit - 4) - r.bottom;
    if (room <= r.height * 0.25) {
      out.add(r);
      continue;
    }
    out.add(ui.Rect.fromLTWH(r.left, r.top, r.width, r.height + math.min(room, r.height)));
  }
  return out;
}

/// 逐像素把原文覆盖掉：沿文字行方向在**两端背景之间做线性插值**。
///
/// 旧实现是「最近边拉线外推」—— 每个像素都从离它最近的那条边外取同行/同列
/// 的颜色，于是整列共用同一个值。金色、木纹、大理石这类有渐变和颗粒的背景
/// 上，整列同色就是一片密集竖条纹；更糟的是那条边上的抗锯齿像素也被整列
/// 复刻下来，条纹里就带上原文轮廓的残影。
///
/// 现在按行（横排）或按列（竖排）取包围盒两侧的背景色，中间线性过渡：
/// 端点只往盒外取 1~3px 并取中位数（避开单点噪点），首尾像素恰好等于边界
/// 外的实际颜色，接缝天然连续，不需要再羽化。
void _restoreBackgroundPixels(
  Uint8List dst, {
  required Uint8List original,
  required ui.Rect rect,
  required int imageW,
  required int imageH,
}) {
  // 外扩量按块尺寸自适应。固定 2px 盖不住大字号笔画的抗锯齿，「第三名」那种
  // 毛笔红字会留一圈红边。
  final pad = (math.min(rect.width, rect.height) * 0.10).clamp(2.0, 10.0);
  final cover = rect.inflate(pad);
  final x0 = math.max(0, cover.left.floor());
  final y0 = math.max(0, cover.top.floor());
  final x1 = math.min(imageW - 1, cover.right.ceil());
  final y1 = math.min(imageH - 1, cover.bottom.ceil());
  if (x1 <= x0 || y1 <= y0) return;

  int at(int x, int y, int ch) {
    final cx = x.clamp(0, imageW - 1);
    final cy = y.clamp(0, imageH - 1);
    return original[(cy * imageW + cx) * 4 + ch];
  }

  // 端点色：只在盒外 1~3px 内取（越近越不会采到邻居），沿边各扫一小段取中位数
  // （抵掉 bbox 边缘残留的文字抗锯齿）。
  //
  // 两个距离都要克制：
  // - 采样距离必须和 pad 脱钩。pad 是为了连抗锯齿一起盖掉、会往外扩到 10px；
  //   采样跟着往外扩就可能越过招牌边缘吃到旁边的色块，擦除区里会拖出明显色带。
  // - 沿边窗口不能大。行高只有几十像素时，±24 的窗口已经扫到同一行里的文字，
  //   中位数被字色一染，插值出来的"背景"本身就带着原文轮廓。
  final span = math.min(6.0, rect.height * 0.2).round().clamp(2, 8);
  const dists = [1, 2, 3];

  List<int> edgeRgb(int x, int y, int dx, int dy) {
    final rs = <int>[];
    final gs = <int>[];
    final bs = <int>[];
    for (final d in dists) {
      for (var j = -span; j <= span; j += 2) {
        final px = dx != 0 ? x + dx * d : x + j;
        final py = dy != 0 ? y + dy * d : y + j;
        rs.add(at(px, py, 0));
        gs.add(at(px, py, 1));
        bs.add(at(px, py, 2));
      }
    }
    rs.sort();
    gs.sort();
    bs.sort();
    final m = rs.length ~/ 2;
    return [rs[m], gs[m], bs[m]];
  }

  if (rect.width >= rect.height) {
    // 横排：逐行在左右两端之间插值。
    final spanX = math.max(1, x1 - x0);
    for (var y = y0; y <= y1; y++) {
      final l = edgeRgb(x0, y, -1, 0);
      final r = edgeRgb(x1, y, 1, 0);
      final vSide = math.min(y - y0, y1 - y);
      for (var x = x0; x <= x1; x++) {
        final t = (x - x0) / spanX;
        final d = math.min(math.min(x - x0, x1 - x), vSide);
        _writeInterpolated(dst, original, (y * imageW + x) * 4, l, r, t, (d / 3.0).clamp(0.0, 1.0));
      }
    }
  } else {
    // 竖排：逐列在上下两端之间插值。
    final spanY = math.max(1, y1 - y0);
    for (var x = x0; x <= x1; x++) {
      final t0 = edgeRgb(x, y0, 0, -1);
      final b0 = edgeRgb(x, y1, 0, 1);
      final hSide = math.min(x - x0, x1 - x);
      for (var y = y0; y <= y1; y++) {
        final t = (y - y0) / spanY;
        final d = math.min(math.min(y - y0, y1 - y), hSide);
        _writeInterpolated(dst, original, (y * imageW + x) * 4, t0, b0, t, (d / 3.0).clamp(0.0, 1.0));
      }
    }
  }
}

/// 写入插值色，并按 [a] 与原始像素混合。
///
/// [a] 是「离 box 边界有多远」的归一值：边界 3px 内从原图渐变到插值结果，
/// 再往里都是插值。不做这层过渡的话，擦除块会有一条清晰的直边，看着像贴了
/// 张补丁。
///
/// 注意这里整块替换、不按亮度差挑像素。试过「只替换与背景差异大的像素，
/// 其余保留纹理」——条纹是没了，颗粒也自然，但中文那种细笔画、小字号西文
/// 的抗锯齿正好落在中等差异区间，权重不足，整行会浮出一层淡影，比补丁更扎眼。
void _writeInterpolated(
  Uint8List dst,
  Uint8List original,
  int i,
  List<int> from,
  List<int> to,
  double t,
  double a,
) {
  for (var ch = 0; ch < 3; ch++) {
    final v = from[ch] + (to[ch] - from[ch]) * t;
    final o = original[i + ch].toDouble();
    dst[i + ch] = (o + (v - o) * a).round().clamp(0, 255);
  }
}

void _drawTranslation(
  ui.Canvas canvas, {
  required String text,
  required ui.Rect rect,
  required int angle,
  required bool rtl,
  required ui.Color color,
}) {
  // 方向先过一遍形状兜底：宽而扁的框即使 OCR 说是竖排，也一律按横排画。
  final turns = ShotLayout.effectiveAngle(area: rect.size, angle: angle) ~/ 90;
  final chars = text.split('').length;
  final vertical = turns == 1 || turns == 3;

  if (vertical) {
    _drawVertical(canvas, text: text, rect: rect, bottomUp: turns == 3, color: color);
    return;
  }

  // 横排：字号从估算值起，**用真实排版结果**一步步往下压，直到段落高度
  // 装进框里。0.62 那类估算在西文长句 + 连字符换行时会低估行数，估少了
  // 就整段溢出框外、压到下一行文字上（「Creating a large-」那段就是这样）。
  var size = ShotLayout.fontSizeFor(area: rect.size, vertical: false, charCount: chars);
  ui.Paragraph paragraph = _buildParagraph(text, rect, size, color, rtl);
  for (var i = 0; i < 10; i++) {
    if (paragraph.height <= rect.height + 0.5 || size <= 6) break;
    size = math.max(6, size * 0.88);
    paragraph = _buildParagraph(text, rect, size, color, rtl);
  }
  // 放得下就居中（保持原文的视觉重心）；放不下就贴顶，否则会整体下沉、
  // 反而离原文位置更远。
  final dy = paragraph.height <= rect.height
      ? rect.top + (rect.height - paragraph.height) / 2
      : rect.top;

  canvas.save();
  // 兜底裁切：极端情况（框只有十几像素高）也不许把字画到隔壁块上。
  canvas.clipRect(rect.inflate(1));
  if (turns == 2) {
    // 180°：整段旋转，保持与原文同样的倒置走向。
    canvas.translate(rect.center.dx, rect.center.dy);
    canvas.rotate(math.pi);
    canvas.translate(-rect.center.dx, -rect.center.dy);
  }
  canvas.drawParagraph(paragraph, ui.Offset(rect.left, dy));
  canvas.restore();
}

ui.Paragraph _buildParagraph(
  String text,
  ui.Rect rect,
  double size,
  ui.Color color,
  bool rtl,
) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(
    textAlign: rtl ? ui.TextAlign.right : ui.TextAlign.left,
    textDirection: rtl ? ui.TextDirection.rtl : ui.TextDirection.ltr,
    fontSize: size,
    fontWeight: ui.FontWeight.w600,
    fontFamily: debugRenderFontFamily,
    // 行数按可用高度算，不再写死 3 —— 写死会让「框很矮、译文很长」时把段落
    // 撑到框外，压到下一行文字上。
    maxLines: math.max(1, math.min(6, (rect.height / (size * 1.32)).floor())),
    ellipsis: '…',
  ))..pushStyle(ui.TextStyle(color: color, fontSize: size, fontFamily: debugRenderFontFamily));
  builder.addText(text);
  final paragraph = builder.build();
  paragraph.layout(ui.ParagraphConstraints(width: rect.width));
  return paragraph;
}

/// 竖排：每列一个字、从上往下；列从右往左推进。270° 时每列从下往上。
void _drawVertical(
  ui.Canvas canvas, {
  required String text,
  required ui.Rect rect,
  required bool bottomUp,
  required ui.Color color,
}) {
  var size = ShotLayout.fontSizeFor(
    area: rect.size,
    vertical: true,
    charCount: text.split('').length,
  );
  // 列宽 × 列数必须装进框宽，否则最后一列会顶出框外（原来是 break 掉，
  // 等于静默吞字）。这里按需缩字号重排，最多缩到 8px。
  List<String> cols = const [];
  var colW = 0.0;
  for (var i = 0; i < 8; i++) {
    final line = size * 1.08;
    final maxRows = math.max(1, (rect.height / line).floor());
    cols = ShotLayout.verticalColumns(text, maxRows);
    colW = math.min(rect.width, size * 1.12);
    if (cols.isEmpty || cols.length * colW <= rect.width + 0.5) break;
    if (size <= 8) break;
    size = math.max(8, size * 0.88);
  }
  if (cols.isEmpty) return;

  final line = size * 1.08;
  canvas.save();
  canvas.clipRect(rect.inflate(1));
  for (var ci = 0; ci < cols.length; ci++) {
    var column = cols[ci];
    if (bottomUp) column = column.split('').reversed.join();
    final x = rect.right - (ci + 1) * colW;
    if (x + colW < rect.left - 1) break;
    for (var ri = 0; ri < column.length; ri++) {
      final builder = ui.ParagraphBuilder(ui.ParagraphStyle(
        textAlign: ui.TextAlign.center,
        fontSize: size,
        fontWeight: ui.FontWeight.w600,
        fontFamily: debugRenderFontFamily,
      ))..pushStyle(ui.TextStyle(color: color, fontSize: size, fontFamily: debugRenderFontFamily));
      builder.addText(column[ri]);
      final paragraph = builder.build();
      paragraph.layout(ui.ParagraphConstraints(width: colW));
      canvas.drawParagraph(paragraph, ui.Offset(x, rect.top + ri * line));
    }
  }
  canvas.restore();
}
