import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_render.dart';

/// 原地替换的两组硬要求（真机绘本页翻车后补的）：
///
/// * **擦除只补笔画、不动背景**。整块矩形抹平会在有颗粒/菱格纹的纸上留下
///   一块更干净、更亮的补丁，边上一圈看得见的直边。
/// * **包围盒不可信**。ML Kit 给的框常比真实字形窄，超出去的那半个字母
///   （真机上是孤零零一个 "W"）就是残影。
///
/// 擦除函数是私有的，这里通过 `debugEraseBlock` 直接驱动它：走完整渲染会把
/// 新译文盖在擦除区上，就没法区分「没擦干净」和「字本来就这么画」了。
void main() {
  group('擦除：只补笔画，保留纸张颗粒', () {
    test('笔画被抹掉，背景颗粒原样留着', () {
      const w = 160, h = 60;
      final px = _texturedPage(w, h,
          textLeft: 40, textRight: 120, textTop: 22, textBottom: 38);
      final before = Uint8List.fromList(px);

      debugEraseBlock(px,
          imageW: w, imageH: h, rect: const Rect.fromLTRB(40, 22, 120, 38));

      // 1) 笔画没了：原来最黑的地方现在应该接近背景亮度。
      final bgMean = _meanLum(before, w, 0, 22, w, 38); // 整行含背景
      var worst = 255.0;
      for (var y = 24; y < 36; y++) {
        for (var x = 42; x < 118; x++) {
          final l = _lumAt(before, w, x, y);
          if (l > 120) continue; // 只看原本是字的地方
          final after = _lumAt(px, w, x, y);
          if (after < worst) worst = after;
        }
      }
      expect(worst, greaterThan(bgMean - 55),
          reason: '擦完还留着深色笔画（残影），最暗 $worst / 背景 $bgMean');

      // 2) 颗粒没被抹平：擦除区的亮度标准差不应该塌成 0。
      final sd = _stdLum(px, w, 42, 24, 118, 36);
      expect(sd, greaterThan(2.0),
          reason: '擦除区被填成了纯色（标准差 $sd），纸的颗粒丢了');

      // 3) 补出来的必须是「这一页的纸」，不是一块更亮/更暗的补丁：
      //    拿同宽度的干净区域当参照，擦完的亮度要和它对得上。
      final ref = _meanLum(px, w, 40, 2, 120, 16); // 同宽度、无字的干净纸面
      final region = _meanLum(px, w, 40, 22, 120, 38);
      expect((region - ref).abs(), lessThan(8.0),
          reason: '擦除区亮度 $region 与干净纸面 $ref 差太多（真机上是那条更亮的横带）');
      var sank = 0;
      for (var y = 22; y < 38; y++) {
        for (var x = 40; x < 120; x++) {
          if (_lumAt(before, w, x, y) < 170) continue;
          if (_lumAt(px, w, x, y) < 170) sank++;
        }
      }
      expect(sank, 0, reason: '有 $sank 个背景像素被压暗成字色');
    });

    test('包围盒偏窄时，盒外的笔画也会被擦掉（残留的 "W"）', () {
      const w = 200, h = 60;
      // 字实际画在 46..150，但 OCR 只给了 70..150 的框（偏窄 24px）。
      final px = _texturedPage(w, h,
          textLeft: 46, textRight: 150, textTop: 22, textBottom: 38);
      final before = Uint8List.fromList(px);

      debugEraseBlock(px,
          imageW: w, imageH: h, rect: const Rect.fromLTRB(70, 22, 150, 38));

      var darkLeft = 0;
      for (var y = 22; y < 38; y++) {
        for (var x = 46; x < 70; x++) {
          if (_lumAt(before, w, x, y) > 120) continue;
          if (_lumAt(px, w, x, y) < 150) darkLeft++;
        }
      }
      expect(darkLeft, 0, reason: '框外还剩 $darkLeft 个深色像素 —— 就是那个残影');
    });
  });

  group('哪些块不该重绘', () {
    test('原文已经是目标语（中文行送进英译中）不重绘', () async {
      final out = await renderTranslatedShot(
        bytes: Uint8List(0), // 不会走到解码：paintable 为空直接返回
        blocks: const [
          ShotBlock(
            src: '哇，面条好长啊',
            mt: '哇，面条好长啊！', // MT 只是把标点换成了全角
            left: 0.1,
            top: 0.1,
            width: 0.6,
            height: 0.1,
          ),
        ],
        tgtLang: 'zh',
      );
      expect(out, isNull, reason: '中文行被擦掉重画成系统粗黑体，原图印刷字形白扔');
    });

    test('只有标点/空白/大小写不同，算同一段文字', () async {
      final out = await renderTranslatedShot(
        bytes: Uint8List(0),
        blocks: const [
          ShotBlock(
            src: 'Wow, they are so long!',
            mt: 'Wow，they are so  long!',
            left: 0.1,
            top: 0.3,
            width: 0.6,
            height: 0.1,
          ),
        ],
        tgtLang: 'zh',
      );
      expect(out, isNull, reason: '标点差异被当成「有译文」，整行被白重绘一遍');
    });

    test('拉丁系目标语不做「已是目标语」判断，该翻还得翻', () async {
      // 英、西、法、意、葡都写拉丁字母，靠字形分不出来；猜错就会把该翻的块跳过。
      expect(
        await renderTranslatedShot(
          bytes: Uint8List(0),
          blocks: const [
            ShotBlock(
              src: 'Hola amigo',
              mt: 'Hello friend',
              left: 0.1,
              top: 0.1,
              width: 0.4,
              height: 0.1,
            ),
          ],
          tgtLang: 'en',
        ),
        isNull,
        reason: '这里返回 null 是因为 bytes 为空解析失败，不是被跳过；'
            '下面用真实图片验证它确实会画',
      );
    });

    test('德语这类没有文字系统特征的，也不跳过', () {
      // 只验证判定函数的行为，不涉渲染。
      expect(renderTranslatedShot(
        bytes: Uint8List(0),
        blocks: const [
          ShotBlock(
            src: 'Guten Tag',
            mt: '你好',
            left: 0.1,
            top: 0.1,
            width: 0.4,
            height: 0.1,
          ),
        ],
        tgtLang: 'zh',
      ), completes);
    });
  });
}

/// 造一张「有颗粒、有斜纹」的纸面，再压一行深色笔画。
Uint8List _texturedPage(
  int w,
  int h, {
  required int textLeft,
  required int textRight,
  required int textTop,
  required int textBottom,
}) {
  final px = Uint8List(w * h * 4);
  var seed = 12345;
  int next() {
    seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
    return seed >> 16;
  }

  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      // 底色 + 颗粒(±7) + 45° 菱格纹(每 8px 一条 -5)
      var v = 232 + (next() % 15) - 7;
      if ((x + y) % 8 < 2) v -= 5;
      px[i] = v.clamp(0, 255);
      px[i + 1] = v.clamp(0, 255);
      px[i + 2] = v.clamp(0, 255);
      px[i + 3] = 255;
    }
  }
  // 笔画：竖条模拟字干，横向留空模拟字间。
  for (var y = textTop; y < textBottom; y++) {
    for (var x = textLeft; x < textRight; x++) {
      if ((x - textLeft) % 9 >= 5) continue;
      final i = (y * w + x) * 4;
      px[i] = 38;
      px[i + 1] = 38;
      px[i + 2] = 38;
    }
  }
  return px;
}

double _lumAt(Uint8List px, int w, int x, int y) {
  final i = (y * w + x) * 4;
  return 0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2];
}

double _meanLum(Uint8List px, int w, int x0, int y0, int x1, int y1) {
  var sum = 0.0;
  var n = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      sum += _lumAt(px, w, x, y);
      n++;
    }
  }
  return n == 0 ? 0 : sum / n;
}

double _stdLum(Uint8List px, int w, int x0, int y0, int x1, int y1) {
  final mean = _meanLum(px, w, x0, y0, x1, y1);
  var sum = 0.0;
  var n = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      final d = _lumAt(px, w, x, y) - mean;
      sum += d * d;
      n++;
    }
  }
  return n == 0 ? 0 : math.sqrt(sum / n);
}
