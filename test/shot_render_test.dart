import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui show Image, ImageByteFormat, instantiateImageCodec;
import 'dart:ui' show Rect, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_layout.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_render.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

void main() {
  group('OCR 方向信息', () {
    test('四分之一圈量化：0/90/180/270', () {
      expect(quarterTurnFromVector(1, 0), 0);
      expect(quarterTurnFromVector(0, 1), 1);
      expect(quarterTurnFromVector(-1, 0), 2);
      expect(quarterTurnFromVector(0, -1), 3);
    });

    test('RTL 语言判定（含 iw 别名与地区后缀）', () {
      expect(languagesAreRtl(['ar']), isTrue);
      expect(languagesAreRtl(['he-IL']), isTrue);
      expect(languagesAreRtl(['iw']), isTrue);
      expect(languagesAreRtl(['en', 'zh']), isFalse);
      expect(languagesAreRtl(const []), isFalse);
    });
  });

  group('原地替换布局纯函数', () {
    test('字号随区域变化且有上下限', () {
      final big = ShotLayout.fontSizeFor(area: const Size(400, 200), vertical: false, charCount: 4);
      final small = ShotLayout.fontSizeFor(area: const Size(40, 20), vertical: false, charCount: 4);
      expect(big, greaterThan(small));
      expect(big, lessThanOrEqualTo(120));
      expect(small, greaterThanOrEqualTo(8));
      final long = ShotLayout.fontSizeFor(area: const Size(100, 50), vertical: false, charCount: 40);
      expect(long, lessThan(ShotLayout.fontSizeFor(area: const Size(100, 50), vertical: false, charCount: 2)));
    });

    test('竖排逐字从上往下，列从右往左；超出高度才换列', () {
      expect(ShotLayout.verticalColumns('EXIT', 8), ['EXIT']);
      expect(ShotLayout.verticalColumns('EXIT', 3), ['EXI', 'T']);
      expect(ShotLayout.verticalColumns('', 3), isEmpty);
    });

    test('宽而扁的框即使 OCR 说是竖排，也一律按横排画', () {
      // 红底招牌那张：「直租热线」「159-9964-6980」被 ML Kit 的角点判成了竖排，
      // 按竖排画就是「一个字一列、从右往左」，字全被打散成乱码。
      const wide = Size(600, 110);
      // 真竖排必须是高瘦：水杯上竖印的 KEEP CROWING 是 95×855。
      const tall = Size(95, 855);
      expect(ShotLayout.effectiveAngle(area: wide, angle: 90), 0);
      expect(ShotLayout.effectiveAngle(area: wide, angle: 270), 0);
      expect(ShotLayout.effectiveAngle(area: tall, angle: 90), 90);
      expect(ShotLayout.effectiveAngle(area: tall, angle: 270), 270);
      // 倒置（180°）不涉及打散，保持原样。
      expect(ShotLayout.effectiveAngle(area: wide, angle: 180), 180);
      expect(ShotLayout.effectiveAngle(area: wide, angle: 0), 0);
    });

    test('竖排字号受高度约束，不会被框宽炸成巨字', () {
      const area = Size(600, 110);
      final s = ShotLayout.fontSizeFor(area: area, vertical: true, charCount: 20);
      expect(s, lessThanOrEqualTo(area.height * 0.92 + 0.01));
      // 真竖排（高瘦框）依旧按宽度取，字不会莫名变小。
      final t = ShotLayout.fontSizeFor(area: const Size(95, 855), vertical: true, charCount: 13);
      expect(t, closeTo(95 * 0.72, 0.5));
    });

    test('字色采样：白底黑字取黑，黑底白字取白', () {
      // 4x4 白色背景，中间一列黑字。
      final light = Uint8List.fromList(List.generate(4 * 4 * 4, (i) => 255));
      for (var y = 1; y <= 2; y++) {
        for (var x = 1; x <= 2; x++) {
          final i = (y * 4 + x) * 4;
          light[i] = light[i + 1] = light[i + 2] = 10;
        }
      }
      final darkColor = ShotLayout.textColorFromRgba(light, 4, 4, const Rect.fromLTWH(1, 1, 2, 2));
      // Flutter 3.x 的 Color.r 是 0~1 的浮点分量。
      expect(darkColor.r, lessThan(0.3));

      final dark = Uint8List.fromList(List.generate(4 * 4 * 4, (i) => 255));
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          final i = (y * 4 + x) * 4;
          if (x >= 1 && x <= 2 && y >= 1 && y <= 2) continue;
          dark[i] = dark[i + 1] = dark[i + 2] = 10;
        }
      }
      final lightColor = ShotLayout.textColorFromRgba(dark, 4, 4, const Rect.fromLTWH(1, 1, 2, 2));
      expect(lightColor.r, greaterThan(0.7));
    });

    // 真机截图（深蓝水杯 + 白色 KEEP CROOMING）：译文被画成 #B3B3B3 灰字。
    // 根因是旧算法取「最亮 1/7 的中位数」，把抗锯齿边缘和背景一起平均了 ——
    // 最亮 1% 实测是 251，中位却只有 179。
    Uint8List bottle({required int fg}) {
      const w = 60, h = 60;
      final px = Uint8List(w * h * 4);
      // 深蓝瓶身作背景
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final i = (y * w + x) * 4;
          px[i] = 24;
          px[i + 1] = 45;
          px[i + 2] = 92;
          px[i + 3] = 255;
        }
      }
      // 包围盒内按竖条纹画字（约一半面积是字），模拟「盒子比字形大」的真实情况
      for (var y = 10; y < 50; y++) {
        for (var x = 10; x < 50; x++) {
          if (x % 4 >= 2) continue; // 留出瓶身底色
          final i = (y * w + x) * 4;
          if (fg == 0) {
            px[i] = 255;
            px[i + 1] = 255;
            px[i + 2] = 255;
          } else {
            px[i] = 255;
            px[i + 1] = 150;
            px[i + 2] = 40; // 橙色字
          }
        }
      }
      return px;
    }

    test('深色背景上的白字必须画成纯白，不能被平均成灰', () {
      final c = ShotLayout.textColorFromRgba(bottle(fg: 0), 60, 60, const Rect.fromLTWH(10, 10, 40, 40));
      expect(c.r, greaterThan(0.96), reason: '白字被平均成灰（真机是 #B3B3B3）');
      expect(c.g, greaterThan(0.96));
      expect(c.b, greaterThan(0.96));
    });

    test('彩色字保色相，不被强行拉成灰度', () {
      final c = ShotLayout.textColorFromRgba(bottle(fg: 1), 60, 60, const Rect.fromLTWH(10, 10, 40, 40));
      expect(c.r, greaterThan(c.g), reason: '橙色字应保持 R>G>B 的色相');
      expect(c.g, greaterThan(c.b));
    });
  });

  group('译文字号按高度预算，不按字符数硬压', () {
    // 奖牌实测：一行 12 字的中文（框 900x65）翻成 63 个字符的英文。旧算法
    // size *= capacity/n 直接缩到原高的 1/3，字小到看不清。
    test('长译文要折行而不是缩成蚂蚁', () {
      const area = Size(900, 65);
      final size = ShotLayout.fontSizeFor(area: area, vertical: false, charCount: 63);
      expect(size, greaterThan(area.height * 0.25), reason: '字号不该低于原字高的 25%');
      final perLine = area.width / (size * 0.62);
      final lines = (63 / perLine).ceil();
      expect(lines, greaterThan(1), reason: '63 个字符本来就该折行，压成一行必然靠字号硬缩');
    });

    test('短译文不无故缩小', () {
      const area = Size(192, 56);
      final size = ShotLayout.fontSizeFor(area: area, vertical: false, charCount: 4);
      expect(size, closeTo(area.height * 0.78, 0.5), reason: '4 个字符一行放得下，应保持基准字号');
    });

    test('排出来的行数不会撑破可用高度太多', () {
      for (final h in [40.0, 65.0, 120.0, 200.0]) {
        const w = 600.0;
        final size = ShotLayout.fontSizeFor(area: Size(w, h), vertical: false, charCount: 80);
        final perLine = w / (size * 0.62);
        final lines = (80 / perLine).ceil();
        expect(
          lines * size * 1.30,
          lessThanOrEqualTo(h * 1.35),
          reason: 'h=$h 时排出的高度 ${lines * size * 1.30} 明显超出可用高度',
        );
      }
    });
  });

  testWidgets('原地替换渲染：示例图上的文字块被译文替掉', (tester) async {
    // FakeAsync 里直接做文件 I/O 会挂住，必须走 runAsync。
    final rendered = await tester.runAsync(() async {
      final bytes = await File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes();
      // 示例图中英文 "No Smoking" 行的包围盒（720x720）。
      // 测试环境字体不含 CJK，用英文译文验证抹除/写回，中文字形由真机覆盖。
      return renderTranslatedShot(
        bytes: bytes,
        blocks: [
          ShotBlock(
            src: 'No Smoking',
            mt: 'STOP',
            left: 354 / 720,
            top: 268 / 720,
            width: 192 / 720,
            height: 56 / 720,
          ),
        ],
      );
    });
    expect(rendered, isNotNull);
    addTearDown(() => rendered!.dispose());
    // 渲染层不再自己编码 PNG，这里显式编码一次再和基线比字节：编码时机变了，
    // 像素必须没变。
    final png = await tester.runAsync(() => encodeShotPng(rendered!));
    // golden 匹配器内部的文件 I/O 在 FakeAsync 里会挂住，放到 runAsync 比对。
    final expected = await tester.runAsync(
      () => File('test/goldens/shot_replace.png').readAsBytes(),
    );
    expect(png, orderedEquals(expected!));
  });

  testWidgets('宽扁块被判成竖排时，渲染结果与横排完全一致', (tester) async {
    Future<ui.Image?> render(int angle) async {
      final bytes = await File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes();
      return renderTranslatedShot(
        bytes: bytes,
        blocks: [
          ShotBlock(
            src: 'No Smoking Area',
            mt: 'NO SMOKING AREA PLEASE',
            left: 120 / 720,
            top: 268 / 720,
            width: 480 / 720,
            height: 56 / 720,
            angle: angle,
          ),
        ],
      );
    }

    final horizontal = await tester.runAsync(() => render(0));
    final misread = await tester.runAsync(() => render(90));
    expect(horizontal, isNotNull);
    expect(misread, isNotNull);
    addTearDown(() {
      horizontal?.dispose();
      misread?.dispose();
    });
    final a = await tester.runAsync(() => _rgbaOf(horizontal!));
    final b = await tester.runAsync(() => _rgbaOf(misread!));
    expect(b!.px, orderedEquals(a!.px));
  });

  testWidgets('译文与原文相同（电话号码/日期）就完全不重绘', (tester) async {
    final bytes = await tester.runAsync(() async =>
        File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes()) as Uint8List;
    final out = await tester.runAsync(
      () => renderTranslatedShot(bytes: bytes, blocks: const [
        ShotBlock(
          src: '159-9964-6980',
          mt: '159-9964-6980',
          left: 0.1,
          top: 0.4,
          width: 0.7,
          height: 0.06,
        ),
      ]),
    );
    expect(out, isNull, reason: '全是无需翻译的块时应返回 null，保留原图');
  });

  testWidgets('纯数字块（电话/门牌）即使 MT 改写了也不重绘', (tester) async {
    final bytes = await tester.runAsync(() async =>
        File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes()) as Uint8List;
    final out = await tester.runAsync(
      () => renderTranslatedShot(bytes: bytes, blocks: const [
        ShotBlock(
          src: '159-9964-6980',
          mt: '159 9964 6980',
          left: 0.1,
          top: 0.4,
          width: 0.7,
          height: 0.06,
        ),
      ]),
    );
    expect(out, isNull, reason: '纯号码不该被换成系统字体重画一遍');
  });

  testWidgets('矮框塞长译文：绘制范围不出「框 + 借来的空白」', (tester) async {
    final raw = await tester.runAsync(() async =>
        File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes()) as Uint8List;
    const boxTop = 260, boxH = 30, boxLeft = 120, boxW = 480;

    final rendered = await tester.runAsync(
      () => renderTranslatedShot(bytes: raw, blocks: const [
        ShotBlock(
          src: '短',
          mt: 'Creating a large-scale professional commercial management platform',
          left: boxLeft / 720,
          top: boxTop / 720,
          width: boxW / 720,
          height: boxH / 720,
        ),
      ]),
    );
    expect(rendered, isNotNull);
    addTearDown(() => rendered!.dispose());

    final before = await tester.runAsync(() => _rgba(raw));
    final after = await tester.runAsync(() => _rgbaOf(rendered!));
    expect(before!.width, after!.width);

    // _expandDown 允许一个块向下借最多「1 倍原高」的空白（翻译比原文长时的
    // 既定策略），所以严格边界是 框底 + 1×框高；再往下必须与原图逐像素相同。
    // 这条兜的是旧实现的真实故障：段落高度无人校验，一句长译文能溢出十几行，
    // 直接压在下一行文字上。
    final y0 = boxTop + boxH * 2 + 2;
    for (var y = y0; y < before.height; y++) {
      final off = y * before.width * 4;
      expect(
        _sameRow(before.px, after.px, off, before.width),
        isTrue,
        reason: 'y=$y 已经超出「框 + 借用空白」，说明译文还在往下溢',
      );
    }
  });
}

class _Rgba {
  _Rgba(this.px, this.width, this.height);
  final Uint8List px;
  final int width;
  final int height;
}

bool _sameRow(Uint8List a, Uint8List b, int offset, int width) {
  for (var i = 0; i < width * 4; i++) {
    if ((a[offset + i] - b[offset + i]).abs() > 2) return false;
  }
  return true;
}

Future<_Rgba> _rgba(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final img = frame.image;
  final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final px = data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  final out = _Rgba(px, img.width, img.height);
  img.dispose();
  codec.dispose();
  return out;
}

/// 直接从已合成的位图取 RGBA（不再经过 PNG 编解码）。
Future<_Rgba> _rgbaOf(ui.Image img) async {
  final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final px = data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  return _Rgba(px, img.width, img.height);
}
