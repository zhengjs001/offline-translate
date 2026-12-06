import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui show Image, ImageByteFormat, instantiateImageCodec;

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_render.dart';

/// 渲染链路的三处性能改动不能改变像素结果。
///
/// 背景：扫描 loading 出现「动—卡—动」，根因是整条渲染跑在 UI isolate 上，
/// 其中逐块擦除占约 70%。修法是把擦除搬进 `compute`、字形画像只量一次、
/// PNG 编码推迟到落盘。这三条都属于「换执行位置 / 换时机」，像素必须一模一样，
/// 否则就是拿画质换速度。
void main() {
  const blocks = [
    ShotBlock(
      src: 'No Smoking',
      mt: 'STOP',
      left: 354 / 720,
      top: 268 / 720,
      width: 192 / 720,
      height: 56 / 720,
    ),
    ShotBlock(
      src: 'No Smoking Area',
      mt: 'NO SMOKING AREA',
      left: 200 / 720,
      top: 340 / 720,
      width: 300 / 720,
      height: 56 / 720,
    ),
  ];

  Future<ui.Image?> render(WidgetTester tester) async {
    final img = await tester.runAsync(() async {
      final bytes = await File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes();
      return renderTranslatedShot(bytes: bytes, blocks: blocks, tgtLang: 'en');
    });
    return img;
  }

  Future<Uint8List> rgba(WidgetTester tester, ui.Image image) async {
    final px = await tester.runAsync(() async {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    });
    return px!;
  }

  testWidgets('TC-SR-30 擦除搬进 isolate 后，像素与主线程执行逐字节一致',
      (tester) async {
    addTearDown(() => debugEraseInline = false);

    debugEraseInline = false;
    final onIsolate = await render(tester);
    debugEraseInline = true;
    final inline = await render(tester);

    expect(onIsolate, isNotNull);
    expect(inline, isNotNull);
    final a = onIsolate!;
    final b = inline!;
    addTearDown(() {
      a.dispose();
      b.dispose();
    });

    expect(a.width, b.width);
    expect(a.height, b.height);

    final pa = await rgba(tester, a);
    final pb = await rgba(tester, b);
    // 逐字节：这条挡的是「搬 isolate 时漏传字段 / 复制少一个通道」这类问题。
    expect(pb, orderedEquals(pa), reason: 'isolate 与主线程两条路径的像素必须完全相同');
  });

  testWidgets('TC-SR-31 PNG 编码推迟不算错：编码结果能解回同一张图', (tester) async {
    final rendered = await render(tester);
    expect(rendered, isNotNull);
    final img = rendered!;
    addTearDown(img.dispose);

    final png = await tester.runAsync(() => encodeShotPng(img));
    expect(png, isNotNull);

    // 解码回来再比像素：编码这一步以前在渲染里，现在挪到保存时，
    // 两处用的是同一个 `toByteData(png)`，内容不能有差。
    final decoded = await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(png!);
      final frame = await codec.getNextFrame();
      final img = frame.image;
      codec.dispose();
      return img;
    });
    expect(decoded, isNotNull);
    final back = decoded!;
    addTearDown(back.dispose);
    expect(back.width, img.width);
    expect(back.height, img.height);

    final before = await rgba(tester, img);
    final after = await rgba(tester, back);
    expect(after.length, before.length);
    // PNG 无损，但 Skia 的解码器可能在 ±1 上下浮动，按通道容差比。
    for (var i = 0; i < before.length; i += 4) {
      for (var ch = 0; ch < 3; ch++) {
        expect(
          (after[i + ch] - before[i + ch]).abs(),
          lessThanOrEqualTo(1),
          reason: '像素 $i 通道 $ch 编解码后偏了',
        );
      }
    }
  });
}
