import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute, visibleForTesting;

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
/// 把逐块译文**原地替换**回图片（W11 修订版）。
///
/// 旧实现是「深色胶囊浮在文字块上方」；这里改成抹掉原文、在原来的位置写上
/// 译文：背景取邻近纹理（纯色兜底），字色从原图采样，字号按区域自适应，
/// 走向按 cornerPoints 推出的角度决定（竖排逐字从上往下写）。
///
/// 返回值是一张 [ui.Image]，**由调用方负责 dispose**；失败返回 null，调用方
/// 保留原图。
///
/// 不再在这里编码 PNG：编码占整条链路的 17%（2048×2896 实测 1.8 秒 JIT），
/// 而显示只需要一张位图。PNG 交给 [encodeShotPng]，在真正落盘（保存 / 写历史）
/// 时才算 —— 那一步用户本来就在等保存结果，不会把扫描动效卡住。
Future<ui.Image?> renderTranslatedShot({
  required Uint8List bytes,
  required List<ShotBlock> blocks,
  String? tgtLang,
}) async {
  final paintable = blocks.where((b) => _needsRedraw(b, tgtLang)).toList();
  if (paintable.isEmpty) return null;

  ui.Image? image;
  ui.Image? patchedImage;
  ui.Image? result;
  var ok = false;
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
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

    // 字色先采完：进 isolate 之后就不需要再碰原始像素了。
    final colors = [
      for (final r in allRects) ShotLayout.textColorFromRgba(pixels, w, h, r),
    ];

    // 擦除 + 量字形画像一起丢到后台 isolate。
    //
    // 这一段占整条渲染链路的约 70%（24 块 / 2048×2896 实测 7.2 秒 JIT）。
    // 留在 UI isolate 上就是「算一段、让出一帧、再算一段」，扫描动效于是
    // 走走停停；搬走之后主线程只剩上传位图与画字（约 12%）。
    final job = _EraseJob(
      original: pixels,
      imageW: w,
      imageH: h,
      rects: [
        for (final r in allRects) ...[r.left, r.top, r.width, r.height],
      ],
    );
    final out = debugEraseInline
        ? _eraseAllBlocks(job)
        : await compute(_eraseAllBlocks, job);
    final patched = out.pixels;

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
      // 原图这一块的「字形画像」：字重、实际字形高度都从像素里量，不靠字号猜。
      // 擦除阶段已经算过一遍，这里直接取回，不再把整块扫第二次。
      final ink = _InkProfile(
        contrast: out.profiles[i][0],
        bgLum: out.profiles[i][1],
        inkLum: out.profiles[i][2],
        glyphHeight: out.profiles[i][3],
        ratio: out.profiles[i][4],
        weight: _weightAt(out.profiles[i][5]),
      );
      _drawTranslation(
        canvas,
        text: b.mt!.trim(),
        rect: drawRects[i],
        anchor: allRects[i],
        angle: b.angle,
        rtl: b.rtl,
        color: colors[i],
        maxSize: ink.glyphHeight * _scriptFactor(b.src, b.mt!.trim()),
        weight: ink.weight,
      );
    }

    final picture = recorder.endRecording();
    result = await picture.toImage(w, h);
    ok = true;
    return result;
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    patchedImage?.dispose();
    // result 正常返回时归调用方所有，只有失败路径才需要在这里回收。
    if (!ok) result?.dispose();
  }
}

/// 仅调试 / 测试用：把擦除改回当前 isolate 同步执行。
///
/// 只影响「在哪算」，像素结果必须与 isolate 路径逐字节一致（有回归用例）。
/// 某些测试环境不允许 spawn isolate 时用它兜底。
bool debugEraseInline = false;

/// 把渲染结果编码成 PNG 字节。
///
/// 与 [renderTranslatedShot] 拆开的原因：显示只要位图，落盘才要字节。编码
/// 一张 2048×2896 的图要 1.8 秒（JIT），放在显示链路上就是纯浪费。
Future<Uint8List?> encodeShotPng(ui.Image image) async {
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) return null;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } catch (_) {
    return null;
  }
}

/// 擦除任务的跨 isolate 载荷。
///
/// 只放基本类型与 [Uint8List]：自定义对象能发，但字段越简单越不会在某次
/// SDK 升级后突然变成「不可发送」。
class _EraseJob {
  _EraseJob({
    required this.original,
    required this.imageW,
    required this.imageH,
    required this.rects,
  });

  final Uint8List original;
  final int imageW;
  final int imageH;

  /// 每块四个 double：left / top / width / height，按块顺序展平。
  final List<double> rects;
}

/// 擦除结果。
class _EraseOut {
  _EraseOut(this.pixels, this.profiles);

  /// 擦完的整图像素（RGBA）。主线程拿到后直接上传成 `ui.Image`。
  final Uint8List pixels;

  /// 每块六个 double：contrast / bgLum / inkLum / glyphHeight / ratio /
  /// weightIndex。字重不直接发 [ui.FontWeight]，避免跨 isolate 发送非基本类型。
  final List<List<double>> profiles;
}

int _weightIndex(ui.FontWeight w) =>
    w == ui.FontWeight.w700 ? 2 : (w == ui.FontWeight.w600 ? 1 : 0);

ui.FontWeight _weightAt(double i) => i >= 2
    ? ui.FontWeight.w700
    : (i >= 1 ? ui.FontWeight.w600 : ui.FontWeight.w500);

/// 后台 isolate 的入口：逐块擦除，顺带把字形画像量出来回传。
///
/// [original] 只读，工作副本单独复制一份 —— 背景还原要拿「没被改过的像素」
/// 当源，原地改会把前一块擦出来的纸色当成后一块的原文。
_EraseOut _eraseAllBlocks(_EraseJob job) {
  final patched = Uint8List.fromList(job.original);
  final count = job.rects.length ~/ 4;
  final profiles = <List<double>>[];
  for (var i = 0; i < count; i++) {
    final r = ui.Rect.fromLTWH(
      job.rects[i * 4],
      job.rects[i * 4 + 1],
      job.rects[i * 4 + 2],
      job.rects[i * 4 + 3],
    );
    final prof = _inkProfile(job.original, job.imageW, job.imageH, r);
    _restoreBackgroundPixels(
      patched,
      original: job.original,
      rect: r,
      imageW: job.imageW,
      imageH: job.imageH,
      profile: prof,
    );
    profiles.add([
      prof.contrast,
      prof.bgLum,
      prof.inkLum,
      prof.glyphHeight,
      prof.ratio,
      _weightIndex(prof.weight).toDouble(),
    ]);
  }
  return _EraseOut(patched, profiles);
}

/// 这一块要不要重画。
///
/// 译文和原文一样（电话号码、日期、纯数字、MT 原样返回的品牌名）时一律跳过：
/// 把原文擦掉再原样写一遍，等于白扔原图的字体、描边和质感，还要冒溢出/错位的
/// 风险 —— 招牌上那串 159-9964-6980 就是这么被换掉字形的。
///
/// [tgtLang] 是本次翻译的目标语。给了它就能多做一道判断：**原文本来就是目标语
/// 的块不重画**。中英双语的书页上，中文那行被送进 en→zh 模型会原样返回，只因
/// 全角/半角标点不同就被当成「有译文」，于是被擦掉重画成系统粗黑体 —— 原图的
/// 印刷字形白扔，还多出一块补丁。这条判断直接把它挡掉。
bool _needsRedraw(ShotBlock b, String? tgtLang) {
  final mt = (b.mt ?? '').trim();
  if (mt.isEmpty) return false;
  final src = b.src.trim();
  if (_sameText(mt, src)) return false;
  if (_alreadyInLanguage(src, tgtLang)) return false;
  // 电话/日期/门牌这类整块只有数字和分隔符的，翻过去还是它，重绘只会把原图的
  // 字形、字重、字距全换成系统字体。招牌上那串 159-9964-6980 尤其明显。
  if (src.length >= 4 && src.replaceAll(RegExp(r'[\d\s\-+()/.:,（）]'), '').isEmpty) {
    return false;
  }
  return true;
}

/// 文本内容是否相同 —— 忽略空白、标点、符号、大小写与全半角差异。
///
/// 只做「逐字节相等」判断时会漏掉一大类：MT 把中文原样返回，但把 `！` 换成
/// `!`、或末尾多一个空格，两边字符串不相等，于是整行被误判为「有译文」而
/// 重画（真机就出现过：中文行被换成粗黑体，还留一块补丁）。
bool _sameText(String a, String b) {
  String norm(String s) => s
      .replaceAll(RegExp(r'[\s\p{P}\p{S}]', unicode: true), '')
      .toLowerCase();
  return norm(a) == norm(b);
}

/// 这段文字是不是**已经是目标语**了。
///
/// 只看文字系统（Han / 假名 / 谚文 / 天城文），拉丁字母系不判断 —— 英、西、法、
/// 意、葡、德都写拉丁字母，靠字形分不出来，猜错就会把该翻的块跳过。宁可多翻
/// 一次，不能少翻。
bool _alreadyInLanguage(String text, String? tgtLang) {
  if (tgtLang == null || tgtLang.isEmpty) return false;
  final lang = tgtLang.toLowerCase().split(RegExp(r'[-_]')).first;

  var han = 0, kana = 0, hangul = 0, deva = 0, letters = 0;
  for (final r in text.runes) {
    if (r >= 0x3040 && r <= 0x30FF) {
      kana++;
      letters++;
    } else if (r >= 0x4E00 && r <= 0x9FFF || r >= 0x3400 && r <= 0x4DBF) {
      han++;
      letters++;
    } else if (r >= 0xAC00 && r <= 0xD7AF) {
      hangul++;
      letters++;
    } else if (r >= 0x900 && r <= 0x97F) {
      deva++;
      letters++;
    } else if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A) || (r >= 0xC0 && r <= 0x24F)) {
      letters++;
    }
  }
  if (letters < 2) return false; // 单字符（"W"、编号）不判，交给数字/相同文本那两条

  switch (lang) {
    case 'zh':
      // 有假名就是日文，不能当中文跳过。
      return kana == 0 && han / letters >= 0.6;
    case 'ja':
      return kana > 0 || han / letters >= 0.8;
    case 'ko':
      return hangul / letters >= 0.5;
    case 'hi':
      return deva / letters >= 0.5;
    default:
      return false;
  }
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

// ---------------------------------------------------------------------------
// 擦除前的测量：这一块的字有多大、笔画有多粗、背景有多花
// ---------------------------------------------------------------------------

/// 只给单测用：直接跑一次擦除，检查「补笔画、留纹理」的边界行为。
///
/// 走完整 `renderTranslatedShot` 会把新译文盖在擦除区上，就分不清「没擦干净」
/// 和「字就是这样画的」了。
@visibleForTesting
void debugEraseBlock(
  Uint8List px, {
  required int imageW,
  required int imageH,
  required ui.Rect rect,
}) {
  _restoreBackgroundPixels(
    px,
    original: Uint8List.fromList(px),
    rect: rect,
    imageW: imageW,
    imageH: imageH,
  );
}

double _lum3(int r, int g, int b) => 0.299 * r + 0.587 * g + 0.114 * b;

/// 一块文字的「字迹画像」。
class _InkProfile {
  const _InkProfile({
    required this.contrast,
    required this.bgLum,
    required this.inkLum,
    required this.glyphHeight,
    required this.ratio,
    required this.weight,
  });

  /// 这一块「字色 - 背景」的亮度差（取绝对值）。所有判定都按它的比例来，
  /// 不按背景的颗粒度来 —— 用 MAD 定阈值时，一张深色招牌（红底白字、背景
  /// 本身就花）会被算成 thr=60，抗锯齿边缘只差 60~90，于是只被半擦，
  /// 真机上就是一层比原文还难看的「骨架淡影」。
  final double contrast;

  /// 判定「这是字」用的亮度差阈值：contrast 的 35%，并夹在 12~80。
  double get thr => (contrast * 0.35).clamp(12.0, 80.0);

  /// 整块共用的纸色（亮度直方图的峰）。
  ///
  /// 只当一个**锚点**用：判定「这一行的纸」时按行做两类聚类，用它在亮/暗两簇
  /// 里挑出哪一簇是纸。直接拿它当阈值不行 —— 招牌有光照渐变，左边 165、右边
  /// 140 的一行，右边会整片被判成「不是背景」。
  final double bgLum;

  /// 整块的字色亮度（离 bgLum 最远的那个极端）。
  final double inkLum;

  /// 字形的真实高度（像素）：只统计有字的那些行，不含包围盒上下的留白。
  final double glyphHeight;

  /// 盒子内「像字的像素」占比，用来估字重。
  final double ratio;

  final ui.FontWeight weight;
}

/// 量一块区域：背景亮度、判定阈值、字形高度、笔画占比 → 字重。
///
/// 为什么要量而不是按包围盒算：ML Kit 的包围盒含上下留白，6 个汉字的框高
/// 会被当成字号，真机上译文比原文大了 40%；字重更是完全没信息，只能一律
/// 按 w600 画，落在细圆体印刷文字旁边就显得又黑又重。
_InkProfile _inkProfile(Uint8List px, int w, int h, ui.Rect rect) {
  double lumAt(int x, int y) {
    final i = (y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4;
    return _lum3(px[i], px[i + 1], px[i + 2]);
  }

  final x0 = math.max(0, rect.left.floor());
  final y0 = math.max(0, rect.top.floor());
  final x1 = math.min(w - 1, rect.right.ceil());
  final y1 = math.min(h - 1, rect.bottom.ceil());
  if (x1 <= x0 || y1 <= y0) {
    return const _InkProfile(
      contrast: 160,
      bgLum: 236,
      inkLum: 40,
      glyphHeight: 12,
      ratio: 0.24,
      weight: ui.FontWeight.w600,
    );
  }

  // 盒外 2~5px 的环形采样：中位数当背景，MAD 当「背景有多花」。
  final ring = <double>[];
  for (var d = 2; d <= 5; d++) {
    for (var x = x0 - d; x <= x1 + d; x += 2) {
      ring.add(lumAt(x, y0 - d));
      ring.add(lumAt(x, y1 + d));
    }
    for (var y = y0 - d; y <= y1 + d; y += 2) {
      ring.add(lumAt(x0 - d, y));
      ring.add(lumAt(x1 + d, y));
    }
  }
  // 背景亮度取**众数**（亮度直方图的峰），不用环形中位数。
  //
  // 环形采样只要有一条边压到别的东西上就全歪：招牌左侧那条红条纹、深色边框，
  // 或者字上方的一条色带，都会把「背景」拉成暗色。之后所有像素都被判成字、
  // 干净取色源也变成那条红带，补出来的就是一层红色雾和一条条竖纹。
  // 面积上背景永远占多数，取峰就稳。
  final hist = List<int>.filled(64, 0);
  for (var y = y0; y <= y1; y += 2) {
    for (var x = x0; x <= x1; x += 2) {
      hist[(lumAt(x, y) / 4).floor().clamp(0, 63)]++;
    }
  }
  var bestBin = 0;
  var bestScore = -1;
  for (var k = 0; k < 64; k++) {
    final score = (k > 0 ? hist[k - 1] : 0) + hist[k] + (k < 63 ? hist[k + 1] : 0);
    if (score > bestScore) {
      bestScore = score;
      bestBin = k;
    }
  }
  var bgLum = bestBin * 4.0 + 2;

  // 盒内亮度分布：离背景最远的那一端就是字色。
  final inside = <double>[];
  for (var y = y0; y <= y1; y += 1) {
    for (var x = x0; x <= x1; x += 1) {
      inside.add(lumAt(x, y));
    }
  }
  inside.sort();
  final lo = inside.isEmpty ? bgLum - 100 : inside[math.max(0, (inside.length * 0.03).floor())];
  final hi = inside.isEmpty
      ? bgLum + 100
      : inside[math.min(inside.length - 1, (inside.length * 0.97).floor())];
  final inkLum = (hi - bgLum).abs() >= (lo - bgLum).abs() ? hi : lo;
  final contrast = (inkLum - bgLum).abs();

  // 兜底：字占到盒子一半以上面积时，直方图的峰其实是**字**不是纸。
  //
  // 密排粗体、只剩一两个字的窄框、笔画粗到几乎没缝的标题都会这样。这时
  // 「按纸色填充」会拿字色去填，整块擦完是一坨黑的 —— 比不擦还糟。判据很
  // 直接：按当前 bgLum 算出来的「像字的像素」超过一半，那 bgLum 就是错的，
  // 翻到另一端去。
  {
    final thr0 = (contrast * 0.35).clamp(12.0, 80.0);
    var off = 0, n = 0;
    for (var y = y0; y <= y1; y += 2) {
      for (var x = x0; x <= x1; x += 2) {
        n++;
        if ((lumAt(x, y) - bgLum).abs() > thr0) off++;
      }
    }
    if (n > 0 && off > n * 0.5) bgLum = inkLum;
  }

  var inkCount = 0, total = 0;
  var top = y1, bottom = y0;
  final thr = (contrast * 0.35).clamp(12.0, 80.0);
  for (var y = y0; y <= y1; y++) {
    var rowInk = 0;
    for (var x = x0; x <= x1; x++) {
      total++;
      if ((lumAt(x, y) - bgLum).abs() > thr) {
        rowInk++;
        inkCount++;
      }
    }
    // 一行只有 1 个像素差得远，多半是噪点；至少要 2 个才算字。
    if (rowInk >= 2) {
      if (y < top) top = y;
      if (y > bottom) bottom = y;
    }
  }
  final ratio = total == 0 ? 0.0 : inkCount / total;
  final glyphH = bottom >= top ? (bottom - top + 1).toDouble() : rect.height * 0.7;

  // 笔画占比估字重：印刷正文约 0.15~0.25，粗标题 0.3 以上。
  final weight = ratio >= 0.30
      ? ui.FontWeight.w700
      : (ratio >= 0.20 ? ui.FontWeight.w600 : ui.FontWeight.w500);

  return _InkProfile(
    contrast: contrast < 20 ? 20 : contrast,
    bgLum: bgLum,
    inkLum: inkLum,
    glyphHeight: glyphH,
    ratio: ratio,
    weight: weight,
  );
}

/// 把擦除工作区逐边外扩到「没有字」为止（最多 24px）。
///
/// 起因是真机上的一个孤零零的 "W"：ML Kit 给的包围盒左边界落在 W 的右半边，
/// 于是擦除时把 W 留在了原地，译文里就多出一个英文字母残影。包围盒不可信，
/// 但「这条边外面还有没有像字的像素」是能直接测的。
ui.Rect _growToInk(
  Uint8List px,
  int w,
  int h,
  ui.Rect cover,
  double thr,
  double bgLum,
) {
  bool inkAt(int x, int y) {
    final i = (y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4;
    final r = px[i];
    final g = px[i + 1];
    final b = px[i + 2];
    // 彩色的东西不算字。招牌上的红圈、色带、logo 只比纸暗一点，但饱和度极高；
    // 不加这条，「往外扩到没有字为止」会一路扩进红圈里，把圆环擦出一个直边
    // 缺口 —— 实测右边界从 350 一路扩到 306，红圈被啃掉一块。
    final mx = math.max(r, math.max(g, b));
    final mn = math.min(r, math.min(g, b));
    if (mx - mn > 48) return false;
    return (_lum3(r, g, b) - bgLum).abs() > thr * 1.2;
  }

  var r = cover;
  bool columnHasInk(double x) {
    final xi = x.floor();
    if (xi < 0 || xi >= w) return false;
    var cnt = 0, seen = 0;
    // 上下各多看 2px：一个字母的笔画撑不满整条带（包围盒有上下留白），而
    // 招牌旁边的墙面、贴边深色边框能 —— 用这个差别把「字」和「墙」分开。
    for (var y = r.top.floor() - 2; y <= r.bottom.ceil() + 2; y++) {
      if (y < 0 || y >= h) continue;
      seen++;
      if (inkAt(xi, y)) cnt++;
    }
    // 「整列都是深色」不是字，是招牌旁边的墙面/深色边框 —— 一路扩过去会把
    // 墙面也刷成背景色（真机上是右边多出一块米色方补丁）。所以只有几乎满
    // 整列（90% 以上）才算墙；真字的笔画列只占六到八成。
    return cnt >= 2 && cnt < seen * 0.9;
  }

  // 容忍字间空隙再停。中英文字都有 5~10px 的间隙，遇到第一列没墨就停，会把
  // 「Wow」的 W 留在框外 —— 那正是真机上那个孤零零的残影。
  final gapTol = (cover.height * 0.6).round().clamp(3, 14);
  // 外扩上限跟着块高走：一行的字高就那么大，包围盒再离谱也不会偏出去三层楼高。
  final maxGrow = (cover.height * 1.2).round().clamp(12, 40);

  double spanEdge(bool left) {
    var edge = left ? r.left : r.right;
    var lastInk = edge;
    var gap = 0;
    for (var i = 0; i < maxGrow; i++) {
      final pos = left ? edge - 1 : edge + 1;
      if (pos < 0 || pos > w - 1) break;
      if (columnHasInk(pos)) {
        lastInk = pos;
        gap = 0;
      } else {
        gap++;
        if (gap > gapTol) break;
      }
      edge = pos;
    }
    return lastInk;
  }

  final l = math.min(r.left, spanEdge(true) - 2);
  final rt = math.max(r.right, spanEdge(false) + 2);
  // 只做左右外扩。上下不动：bbox 少算一个降部（y/g/p）由 pad 兜住就够了，
  // 而上下外扩一旦吃到相邻行的字，就会把人家的原文也抹掉一块。
  return ui.Rect.fromLTRB(l, r.top, rt, r.bottom);
}
/// 把原文擦掉，补回「这一页的纸」。
///
/// 三步，缺一步都不行：
///
/// 1. **每行（竖排每列）量一个纸色** —— 取这一行里看着像背景的像素的中位数。
///    取左右两个端点做插值不行：端点只要压到一点别的东西就全歪（招牌左侧那
///    个红圈、贴边的深色边框、隔壁墙面），整行会被插成红色横带，真机上就是
///    一排粉红/灰的斑马纹。一行之内纸色几乎不变，中位数最稳。
/// 2. **补回颗粒与菱格纹** —— 见下面 `deviations`。只填平色的话，这一块会比
///    周围干净一档，眼睛一眼就看出补过。
/// 3. **边界羽化** —— 但边界上压着笔画时不羽化。字顶那一行只替换 2/3 的话，
///    译文上方会浮出一道半透明的灰线。
void _restoreBackgroundPixels(
  Uint8List dst, {
  required Uint8List original,
  required ui.Rect rect,
  required int imageW,
  required int imageH,
  /// 已经量好的字形画像。同一个块在整条链路里会被用到两次（擦除要阈值、
  /// 画字要字高与字重），以前两处各算一遍，一张 24 块的书页白跑 24 次整块扫描。
  /// 调用方算一次传进来；不给就自己量（`debugEraseBlock` 这类单点调用）。
  _InkProfile? profile,
}) {
  final prof = profile ?? _inkProfile(original, imageW, imageH, rect);
  var cover = rect.inflate((math.min(rect.width, rect.height) * 0.10).clamp(2.0, 10.0));
  // ML Kit 的包围盒经常比真实字形窄：落在盒外的那半个字母（真机上是孤零零
  // 一个 "W"）留在原地就是残影。逐边往外扩，只要新扩进来的一条里还有像字的
  // 像素就继续。
  cover = _growToInk(original, imageW, imageH, cover, prof.thr, prof.bgLum);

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

  // 每行（竖排每列）取一个「这一行的纸色」：把这行里看着像背景的像素求中位数。
  //
  // 为什么不取左右两个端点再插值：端点只要压到一点别的东西就全歪 —— 招牌左侧
  // 那个红圈、贴边的深色边框、隔壁墙面，都会让整行插成红色的横向条纹（真机上
  // 就是一排粉红/灰的斑马纹）。一行之内纸的颜色本来就几乎不变，取中位数最稳：
  // 少量红像素只占少数，中位数仍然是纸。
  final horizontal = rect.width >= rect.height;
  final span = horizontal ? (x1 - x0 + 1) : (y1 - y0 + 1);
  final lineCount = horizontal ? (y1 - y0 + 1) : (x1 - x0 + 1);
  // 「像背景」的容差：纸的颗粒、菱格纹、JPEG 块噪声都落在这一带里。
  final bgLike = prof.contrast * 0.12;
  // 「确定是纸」的严门槛。
  //
  // 只看「和纸色差得不多」是不够的：笔画外沿那一圈抗锯齿像素离纸色只差
  // 10~15，落在宽门槛里就被当成纸**原样保留**了。它们在字的外面连成一圈
  // 淡边，放大 3 倍就能顺着这圈边把字认出来 —— 而整块统计量完全正常
  // （字区比纸面只暗 0.8，和字形掩码的相关系数 -0.12）。所以真正的问题不是
  // 「填错色」，是「该填的地方没填」。
  final strictLike = math.max(3.5, prof.contrast * 0.05);

  // 「这一块纸面安静不安静」只看**高频噪点**，不看有多少像素落在某个阈值里。
  //
  // 拍出来的照片噪点和渐变都大，颗粒本身就是 ±5~10，笔画外那圈抗锯齿淡边埋在
  // 里面根本看不出来，也就没有「留着淡边」的问题；印刷品/翻拍页面的纸面很干净，
  // 那一圈就变成了唯一看得见的东西。判据取「相邻像素差的绝对值的中位数」：
  // 只反映高频颗粒，纸面的缓变渐变几乎不贡献，文字边缘被 loose 掩码挡在外面。
  var grainDeltas = <double>[];
  final stepX = math.max(1, ((x1 - x0) / 120).round());
  final stepY = math.max(1, ((y1 - y0) / 60).round());
  for (var y = y0.toInt(); y <= y1; y += stepY) {
    for (var x = x0.toInt(); x + stepX <= x1; x += stepX) {
      final a0 = _lum3(at(x, y, 0), at(x, y, 1), at(x, y, 2));
      final a1 = _lum3(at(x + stepX, y, 0), at(x + stepX, y, 1), at(x + stepX, y, 2));
      if ((a0 - prof.bgLum).abs() > bgLike || (a1 - prof.bgLum).abs() > bgLike) {
        continue;
      }
      grainDeltas.add((a1 - a0).abs());
    }
  }
  grainDeltas.sort();
  // 中位数 × 1.4826/√2：把「相邻差」换算成单像素标准差。
  final grainSigma = grainDeltas.isEmpty
      ? 99.0
      : grainDeltas[grainDeltas.length ~/ 2] * 1.05;
  final quietPaper = grainSigma <= strictLike * 0.55;


  // 沿文字方向第 i 个像素、第 line 行的坐标。横排和竖排只有这一个差别，
  // 后面所有逻辑都按 (line, i) 走，不再写两遍。
  int pixX(int line, int i) => horizontal ? (x0 + i) : (x0 + line);
  int pixY(int line, int i) => horizontal ? (y0 + line) : (y0 + i);

  // 0) 逐行定「这一行的纸」：拿整块共用的 bgLum 当阈值是不行的。
  //
  // 招牌、书页都有光照渐变，一行之内左边纸 165、右边 140；共用一个阈值时右边
  // 整片被判成「不是背景」，那一带的插值端点全没了，整段退化成常数色块（实测
  // 右半行被填成一整块 122，比原来的字还显眼）。所以每行用 1D 两类聚类
  // （纸 / 字）自己定纸色，天然跟着这一行的明暗走。
  final rowPaper = Float32List(lineCount);
  for (var line = 0; line < lineCount; line++) {
    var paper = prof.bgLum;
    var ink = prof.inkLum;
    for (var it = 0; it < 4; it++) {
      var s1 = 0.0, n1 = 0, s2 = 0.0, n2 = 0;
      for (var i = 0; i < span; i++) {
        final l = _lum3(
            at(pixX(line, i), pixY(line, i), 0),
            at(pixX(line, i), pixY(line, i), 1),
            at(pixX(line, i), pixY(line, i), 2));
        if ((l - paper).abs() <= (l - ink).abs()) {
          s1 += l;
          n1++;
        } else {
          s2 += l;
          n2++;
        }
      }
      if (n1 == 0 || n2 == 0) break;
      paper = s1 / n1;
      ink = s2 / n2;
    }
    // 哪一簇是纸：离整块的 bgLum 更近的那一簇（白字深底的反向招牌也认得出）。
    rowPaper[line] =
        (paper - prof.bgLum).abs() <= (ink - prof.bgLum).abs()
            ? paper
            : ink;
  }

  // 1) 每行的背景样本：只留「看着像背景」的像素，按 r,g,b 平铺存。
  final samples = List<List<int>?>.filled(lineCount, null);
  for (var k = 0; k < lineCount; k++) {
    final buf = <int>[];
    for (var i = 0; i < span; i++) {
      final x = pixX(k, i);
      final y = pixY(k, i);
      final r = at(x, y, 0);
      final g = at(x, y, 1);
      final b = at(x, y, 2);
      if ((_lum3(r, g, b) - rowPaper[k]).abs() > bgLike) continue;
      buf
        ..add(r)
        ..add(g)
        ..add(b);
    }
    if (buf.isNotEmpty) samples[k] = buf;
  }

  // 2) 每行的纸色 = 这一行背景样本的中位数。
  final colors = List<List<int>?>.filled(lineCount, null);
  for (var k = 0; k < lineCount; k++) {
    final s = samples[k];
    // 不足 6 个样本（18 个分量）的一行不可信，交给下面的补空逻辑。
    if (s == null || s.length < 18) continue;
    final rs = <int>[];
    final gs = <int>[];
    final bs = <int>[];
    for (var i = 0; i < s.length; i += 3) {
      rs.add(s[i]);
      gs.add(s[i + 1]);
      bs.add(s[i + 2]);
    }
    rs.sort();
    gs.sort();
    bs.sort();
    final m = rs.length ~/ 2;
    colors[k] = [rs[m], gs[m], bs[m]];
  }

  // 补空 + 垂直中值平滑（5 个采样），修掉个别行取色偏差造成的条纹。
  //
  // 这一路现在是**兜底**：正常情况下第 3 步会按行逐像素插值，只有整行都是字
  // （密排粗体、细窄的框）时才退回这里的行间中位数。
  final fallback = prof.bgLum.round().clamp(0, 255);
  for (var k = 0; k < lineCount; k++) {
    if (colors[k] != null) continue;
    for (var d = 1; d < lineCount; d++) {
      final a = k - d, b = k + d;
      if (a >= 0 && colors[a] != null) {
        colors[k] = colors[a];
        break;
      }
      if (b < lineCount && colors[b] != null) {
        colors[k] = colors[b];
        break;
      }
    }
    colors[k] ??= [fallback, fallback, fallback];
  }
  final smoothed = List<List<int>>.generate(lineCount, (k) {
    final rs = <int>[];
    final gs = <int>[];
    final bs = <int>[];
    for (var j = -2; j <= 2; j++) {
      final i = (k + j).clamp(0, lineCount - 1);
      final c = colors[i]!;
      rs.add(c[0]);
      gs.add(c[1]);
      bs.add(c[2]);
    }
    rs.sort();
    gs.sort();
    bs.sort();
    return [rs[2], gs[2], bs[2]];
  });

  // 每行的逐像素填充值（r,g,b 平铺）：第 3 步算，第 4 步用。
  final lineFill = List<Int32List?>.filled(lineCount, null);
  // 每行实测的纸粒标准差，写回时按坐标生成噪声用。
  final lineGrain = List<double>.filled(lineCount, 2.5);

  // 3) 逐像素补：在两个最近的背景像素之间线性插值。
  //
  // 为什么不是「每行取一个中位数填平」：招牌、书页都有光照渐变，一行之内从
  // 左到右能差十几个亮度。用一行一个常数去填，字多的那一侧（这一行的背景
  // 样本只能取到旁边亮的那一半）就会整体偏亮，形成一个**和文字同形状的亮
  // 斑** —— 真机上就是一层「幽灵字」，比不擦还难看。插值用的是紧挨着笔画的
  // 那个背景像素，天然带着渐变。
  //
  // 顺带把颗粒也保住了：填充值逐行取样，行与行之间的起伏一点没丢；只有笔画
  // 宽度那几像素（3~8px）是插出来的，看不出平。宽缝（字与字之间）会用左右
  // 两个真实像素的颜色过渡，不会出现一块死板的色块。
  for (var line = 0; line < lineCount; line++) {
    final v = Int32List(span * 3);
    final known = Uint8List(span);

    var knownCount = 0;
    final tol = bgLike;
    for (var i = 0; i < span; i++) {
      final x = pixX(line, i);
      final y = pixY(line, i);
      final r = at(x, y, 0);
      final g = at(x, y, 1);
      final b = at(x, y, 2);
      if ((_lum3(r, g, b) - rowPaper[line]).abs() > tol) continue;
      known[i] = 1;
      knownCount++;
      v[i * 3] = r;
      v[i * 3 + 1] = g;
      v[i * 3 + 2] = b;
    }
    // 端点再筛一道：贴着笔画 2px 内的不算。
    //
    // 这一圈像素是抗锯齿过渡色，离纸色只差十几，按值筛不掉，但被当成端点原样
    // 保留下来之后，它们在字的外面连成一圈淡边 —— 放大看仍然认得出字形（书页
    // 那一张就是这样，整块统计量完全正常，残差只有 3.6）。按位置筛只影响
    // 「谁当端点」，不影响谁被填充，所以不会像逐行收紧阈值那样拉出横道子。
    //
    // 前提仍然是「这一块纸面够安静」：照片类纸面噪点本来就有 ±10，那一圈淡边
    // 埋在噪点里看不出来，硬筛反而会把端点筛没。
    if (quietPaper) {
      final cleanAnchor = Uint8List(span);
      var cleanCount = 0;
      for (var i = 0; i < span; i++) {
        if (known[i] != 1) continue;
        var touchesInk = false;
        for (var j = i - 1; j <= i + 1; j++) {
          if (j < 0 || j >= span) continue;
          if (known[j] != 1) {
            touchesInk = true;
            break;
          }
        }
        if (touchesInk) continue;
        cleanAnchor[i] = 1;
        cleanCount++;
      }
      if (cleanCount >= 3 && cleanCount >= span * 0.15) {
        for (var i = 0; i < span; i++) {
          known[i] = cleanAnchor[i];
        }
        knownCount = cleanCount;
      }
    }

    // 整行没有一个像素像背景（密排粗体、细窄的框）：这一行只能用行间中位数。
    if (knownCount == 0) {
      final c = smoothed[line];
      for (var i = 0; i < span; i++) {
        v[i * 3] = c[0];
        v[i * 3 + 1] = c[1];
        v[i * 3 + 2] = c[2];
      }
      lineFill[line] = v;
      continue;
    }

    // 去尖刺：紧贴笔画的那一圈像素带着 JPEG 的「亮边」—— 深色字周围的振铃比
    // 纸还亮十几个亮度。它们离纸色不远，会被当成背景采样，于是插值出来的笔画
    // 填充整体偏亮 3~10，在原来字的位置留下一层淡影（实测正偏差 3.1）。
    //
    // 沿行取 ±7 邻域内**已知像素**的中位数把这类尖峰抹掉。窗口要够宽：JPEG
    // 的振铃能拖 3~5px，窗口窄了中位数还落在亮边上。而笔画本身在这一步之前
    // 就被排除了，所以窗口再宽也不会把字色混进来；中位数本身又保留从左到右
    // 的明暗渐变，不会把纸面拉平。
    final clean = Int32List(span * 3);
    for (var i = 0; i < span; i++) {
      for (var ch = 0; ch < 3; ch++) {
        final buf = <int>[];
        for (var j = math.max(0, i - 7); j <= math.min(span - 1, i + 7); j++) {
          if (known[j] == 1) buf.add(v[j * 3 + ch]);
        }
        if (buf.isEmpty) {
          clean[i * 3 + ch] = v[i * 3 + ch];
        } else {
          buf.sort();
          clean[i * 3 + ch] = buf[buf.length ~/ 2];
        }
      }
    }

    // 哪些位置可以原样用：本身像背景，且和邻域中位数差得不多。差得多的就是
    // 紧贴笔画的那条亮边/暗边，属于字的一部分，得一起换掉。
    final ok = Uint8List(span);
    final tolClean = math.max(6.0, prof.contrast * 0.05);
    for (var i = 0; i < span; i++) {
      if (known[i] != 1) continue;
      // 逐通道比，不能只比亮度：JPEG 的色度振铃能在亮度几乎不变的情况下把
      // 蓝/红通道推高十几，只按亮度筛的话这些像素会被原样留下，擦完那一片
      // 就是偏蓝的（实测蓝通道 +6、红通道 -1，看着像一块洗过的印子）。
      var outlier = false;
      for (var ch = 0; ch < 3; ch++) {
        if ((v[i * 3 + ch] - clean[i * 3 + ch]).abs() > tolClean) {
          outlier = true;
          break;
        }
      }
      if (outlier) continue;
      ok[i] = 1;
    }

    // 紧贴笔画的像素不删，只**换值**：换成同一行最近那个「干净端点」的值。
    //
    // JPEG 的色度是半采样存的，振铃会污染笔画外 2~4px 的那圈纸，那圈比真纸
    // 偏蓝 6~10 个亮度。直接把这圈从端点里删掉，密排行会一个端点都不剩（右
    // 半边被填成一块常数色，比偏色难看多了）；换成干净值就能两头都要：端点
    // 依然密，取值是干净的。
    final cleanOk = Uint8List(span);
    for (var i = 0; i < span; i++) {
      if (ok[i] == 0) continue;
      var nearInk = false;
      for (var j = math.max(0, i - 2); j <= math.min(span - 1, i + 2); j++) {
        if (known[j] == 0) {
          nearInk = true;
          break;
        }
      }
      if (!nearInk) cleanOk[i] = 1;
    }
    for (var i = 0; i < span; i++) {
      if (ok[i] == 0 || cleanOk[i] == 1) continue;
      var src = -1;
      for (var d = 1; d <= 8 && src < 0; d++) {
        if (i - d >= 0 && cleanOk[i - d] == 1) {
          src = i - d;
        } else if (i + d < span && cleanOk[i + d] == 1) {
          src = i + d;
        }
      }
      if (src < 0) {
        ok[i] = 0;
        continue;
      }
      v[i * 3] = v[src * 3];
      v[i * 3 + 1] = v[src * 3 + 1];
      v[i * 3 + 2] = v[src * 3 + 2];
    }

    // 兜底：严格档筛完如果几乎没剩几个可用像素（字距很密的行，几乎每个纸面
    // 像素都贴着笔画），就放宽到「只要像背景」。
    var okCount = 0;
    for (var i = 0; i < span; i++) {
      if (ok[i] == 1) okCount++;
    }
    if (okCount < 2) {
      for (var i = 0; i < span; i++) {
        ok[i] = known[i];
      }
      okCount = 0;
      for (var i = 0; i < span; i++) {
        if (ok[i] == 1) okCount++;
      }
    }

    if (okCount < 2) {
      // 这一行全是字，连一个可信的纸色点都没有：退回行间中位数（它至少跨行
      // 平滑过，不会比一整行都是字更糟）。
      for (var i = 0; i < span; i++) {
        for (var ch = 0; ch < 3; ch++) {
          v[i * 3 + ch] = clean[i * 3 + ch];
        }
      }
      lineFill[line] = v;
      continue;
    }

    // 剩下的空档在两个最近的「可用」像素之间线性插值。
    //
    // 端点用的是**原值**，不是去尖刺后的中位数：中位数那一步只是用来判「哪些
    // 像素是纸」，它的采样窗口里还混着振铃。拿它当端点，蓝色会被抬 6 个亮度，
    // 擦出来的那块比周围冷一点，看着像一块洗过的印子。
    var gapStart = -1;
    for (var i = 0; i < span; i++) {
      if (ok[i] == 1) {
        if (gapStart >= 0) {
          if (gapStart == 0) {
            // 开头就是笔画：延用右边第一个可用的背景像素。
            for (var j = 0; j < i; j++) {
              for (var ch = 0; ch < 3; ch++) {
                v[j * 3 + ch] = v[i * 3 + ch];
              }
            }
          } else {
            final a0 = gapStart - 1;
            final gap = i - a0;
            for (var j = gapStart; j < i; j++) {
              final t = (j - a0) / gap;
              for (var ch = 0; ch < 3; ch++) {
                final from = v[a0 * 3 + ch];
                v[j * 3 + ch] = from + ((v[i * 3 + ch] - from) * t).round();
              }
            }
          }
          gapStart = -1;
        }
      } else if (gapStart < 0) {
        gapStart = i;
      }
    }
    // 结尾是笔画：延用左边最后一个可用的背景像素。
    if (gapStart >= 0) {
      final src = gapStart - 1;
      for (var j = gapStart; j < span; j++) {
        for (var ch = 0; ch < 3; ch++) {
          v[j * 3 + ch] = v[src * 3 + ch];
        }
      }
    }

    // 最后把颗粒还回去。插值出来那几像素是平的，周围纸面是麻的，眼睛会把
    // 「更干净」直接看成一块补丁 —— 这是「擦完还看得出补过」的最后一层。
    //
    // 这里**不再从邻像素搬起伏**。搬家的做法是把「原值 − 邻域中位数」当成纸粒，
    // 可贴着笔画那一圈的差值其实是抗锯齿和 JPEG 振铃，削到 ±8 之后沿笔画宽度
    // 抹开，等于把字重新画了一遍：整块残差只有 3.6、和字形掩码的相关系数接近 0，
    // 但 3 倍放大下 "Wow, they a" 依然认得出 —— 人眼对「有形状的低对比纹理」
    // 极其敏感，统计量根本测不出来。
    //
    // 所以改成按坐标哈希生成噪声：和原文完全无关，不可能带出字形；只加在亮度
    // 上（三通道同量），不会撒出彩色麻点。幅度取干净像素的实测标准差。
    var gSum = 0.0;
    var gSum2 = 0.0;
    var gN = 0;
    for (var i = 0; i < span; i++) {
      if (ok[i] != 1) continue;
      if (i < 1 || i > span - 2 || ok[i - 1] != 1 || ok[i + 1] != 1) continue;
      var big = false;
      for (var ch = 0; ch < 3; ch++) {
        if ((v[i * 3 + ch] - clean[i * 3 + ch]).abs() > math.max(3.0, prof.contrast * 0.04)) {
          big = true;
          break;
        }
      }
      if (big) continue;
      final d = (v[i * 3] - clean[i * 3]).toDouble();
      gSum += d;
      gSum2 += d * d;
      gN++;
    }
    var grainStd = 0.0;
    if (gN >= 8) {
      final mean = gSum / gN;
      grainStd = math.sqrt(math.max(0.0, gSum2 / gN - mean * mean));
    }
    // 量不出来（这一行全是字）就借整块对比度估一个保守值。
    if (grainStd < 1.0) grainStd = math.min(3.0, prof.contrast * 0.03);
    grainStd = grainStd.clamp(1.0, 6.0);

    lineGrain[line] = grainStd;
    lineFill[line] = v;
  }

  // 3.5) 跨行取中位数。
  //
  // 逐行独立算填充值，总会有那么几行因为端点偏少或者碰到了纸面上的一道折痕
  // 而整体偏暗（招牌那张图上有一行比邻居暗 11 个亮度，肉眼就是一条横道子）。
  // 一条横贯整个块的道子比「补丁」显眼得多，所以这里对每一列取上下 5 行的中
  // 位数：孤立的偏差行被邻居顶掉，而真正的上下渐变（中位数保序）原样留着。
  final smoothedFill = List<Int32List?>.filled(lineCount, null);
  for (var line = 0; line < lineCount; line++) {
    if (lineFill[line] == null) continue;
    final out = Int32List(span * 3);
    final rs = List<int>.filled(5, 0);
    final gs = List<int>.filled(5, 0);
    final bs = List<int>.filled(5, 0);
    for (var i = 0; i < span; i++) {
      for (var k = 0; k < 5; k++) {
        final src = lineFill[(line + k - 2).clamp(0, lineCount - 1)];
        final vv = src ?? lineFill[line]!;
        rs[k] = vv[i * 3];
        gs[k] = vv[i * 3 + 1];
        bs[k] = vv[i * 3 + 2];
      }
      rs.sort();
      gs.sort();
      bs.sort();
      out[i * 3] = rs[2];
      out[i * 3 + 1] = gs[2];
      out[i * 3 + 2] = bs[2];
    }
    smoothedFill[line] = out;
  }

  // 4) 写回：噪声 + 边界羽化。
  for (var line = 0; line < lineCount; line++) {
    final v = smoothedFill[line];
    if (v == null) continue;
    final grainStd = lineGrain[line];
    for (var i = 0; i < span; i++) {
      final x = pixX(line, i);
      final y = pixY(line, i);
      final idx = (y * imageW + x) * 4;
      // 沿文字方向 2px、垂直文字方向 3px 的羽化，避免出现一条硬直边。
      final along = math.min(i, span - 1 - i) / 2.0;
      final across = math.min(line, lineCount - 1 - line) / 3.0;
      var a = math.min(along, across).clamp(0.0, 1.0);
      // 但边界上要是还压着笔画，就必须整个换掉：字顶那一行只被替换 2/3
      // 的话，译文上方会浮出一道半透明的灰线。
      if ((_lum3(original[idx], original[idx + 1], original[idx + 2]) -
                  rowPaper[line])
              .abs() >
          bgLike) {
        a = 1.0;
      }
      if (a <= 0) continue;
      // 两个均匀分布相加 → 三角分布，边缘比纯均匀更像纸粒；std ≈ 0.408*amp。
      final u1 = (_hash2(x, y) & 0xFFFF) / 65535.0 - 0.5;
      final u2 = ((_hash2(x, y) >> 16) & 0xFFFF) / 65535.0 - 0.5;
      final dn = (u1 + u2) * (grainStd / 0.408);
      for (var ch = 0; ch < 3; ch++) {
        final t = (v[i * 3 + ch] + dn).clamp(0, 255).toDouble();
        final o = original[idx + ch].toDouble();
        dst[idx + ch] = (o + (t - o) * a).round().clamp(0, 255);
      }
    }
  }
}

void _drawTranslation(
  ui.Canvas canvas, {
  required String text,
  required ui.Rect rect,
  required ui.Rect anchor,
  required int angle,
  required bool rtl,
  required ui.Color color,
  required double maxSize,
  required ui.FontWeight weight,
}) {
  // 方向先过一遍形状兜底：宽而扁的框即使 OCR 说是竖排，也一律按横排画。
  final turns = ShotLayout.effectiveAngle(area: rect.size, angle: angle) ~/ 90;
  final chars = text.split('').length;
  final vertical = turns == 1 || turns == 3;

  if (vertical) {
    _drawVertical(canvas, text: text, rect: rect, bottomUp: turns == 3, color: color, weight: weight);
    return;
  }

  // 横排：字号从估算值起，**用真实排版结果**一步步往下压，直到段落高度
  // 装进框里。0.62 那类估算在西文长句 + 连字符换行时会低估行数，估少了
  // 就整段溢出框外、压到下一行文字上（「Creating a large-」那段就是这样）。
  //
  // 上限取原图实测的字形高度：按框高取会让短译文被撑大 —— 6 个汉字的译文
  // 在 56px 高的框里排成满宽，字号比原文大 40%，一眼就看得出是贴上去的。
  final cap = maxSize.clamp(rect.height * 0.35, rect.height);
  var size = math.min(
    ShotLayout.fontSizeFor(area: rect.size, vertical: false, charCount: chars),
    cap,
  );
  ui.Paragraph paragraph = _buildParagraph(text, rect, size, color, rtl, weight);
  for (var i = 0; i < 10; i++) {
    if (paragraph.height <= rect.height + 0.5 || size <= 6) break;
    size = math.max(6, size * 0.88);
    paragraph = _buildParagraph(text, rect, size, color, rtl, weight);
  }
  // 竖直位置一律以**原块**为准：rect 可能为了放下长译文向下扩过，按它居中
  // 会让译文整体往下滑，离原文基线越来越远。
  double dy;
  if (paragraph.height <= anchor.height) {
    dy = anchor.top + (anchor.height - paragraph.height) / 2;
  } else {
    dy = anchor.top;
  }
  dy = dy.clamp(rect.top, math.max(rect.top, rect.bottom - paragraph.height));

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
  ui.FontWeight weight,
) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(
    textAlign: rtl ? ui.TextAlign.right : ui.TextAlign.left,
    textDirection: rtl ? ui.TextDirection.rtl : ui.TextDirection.ltr,
    fontSize: size,
    fontWeight: weight,
    fontFamily: debugRenderFontFamily,
    // 行数按可用高度算，不再写死 3 —— 写死会让「框很矮、译文很长」时把段落
    // 撑到框外，压到下一行文字上。
    maxLines: math.max(1, math.min(6, (rect.height / (size * 1.32)).floor())),
    ellipsis: '…',
  ))
    ..pushStyle(ui.TextStyle(
      color: color,
      fontSize: size,
      fontWeight: weight,
      fontFamily: debugRenderFontFamily,
    ));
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
  ui.FontWeight weight = ui.FontWeight.w600,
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
        fontWeight: weight,
        fontFamily: debugRenderFontFamily,
      ))
        ..pushStyle(ui.TextStyle(
          color: color,
          fontSize: size,
          fontWeight: weight,
          fontFamily: debugRenderFontFamily,
        ));
      builder.addText(column[ri]);
      final paragraph = builder.build();
      paragraph.layout(ui.ParagraphConstraints(width: colW));
      canvas.drawParagraph(paragraph, ui.Offset(x, rect.top + ri * line));
    }
  }
  canvas.restore();
}

/// 逐像素噪声用的确定性散列：同一个坐标永远得到同一个值，出图可复现。
int _hash2(int x, int y) {
  var h = (x * 374761393 + y * 668265263) & 0x7FFFFFFF;
  h = (h ^ (h >> 13)) * 1274126177 & 0x7FFFFFFF;
  return (h ^ (h >> 16)) & 0x7FFFFFFF;
}

/// 源文和译文不是同一种文字系统时，字号要按字形高度折算。
///
/// 「字号上限 = 原图实测字形高度」这条规则对同文字系统成立：中文换中文，同一个
/// 高度就一样大。但汉字占满 em 框（约 0.88 em），拉丁字母的实际高度只有
/// 0.7 em 上下，同样字号换成英文看着就大了一号 —— 中译英时整句英文会撑成两行、
/// 压到下一行原文上。按 0.75 折算，英文的实际视觉高度才和原来的汉字对齐。
double _scriptFactor(String src, String mt) {
  int cjk(String s) {
    var n = 0, letters = 0;
    for (final r in s.runes) {
      if (r < 0x41) continue;
      final isHan = (r >= 0x4E00 && r <= 0x9FFF) || (r >= 0x3040 && r <= 0x30FF);
      final isLatin = (r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A);
      if (isHan) {
        n++;
        letters++;
      } else if (isLatin) {
        letters++;
      }
    }
    if (letters == 0) return 0;
    return (n * 100) ~/ letters;
  }

  final srcHan = cjk(src) >= 30;
  final mtHan = cjk(mt) >= 30;
  if (srcHan && !mtHan) return 0.75;
  if (!srcHan && mtHan) return 1.08;
  return 1;
}
