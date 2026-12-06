import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_render.dart';

/// 拿一张真实照片（中英双语的儿童绘本内页）跑一遍「原地替换」，把结果 dump 到
/// `.tmp_shots/` 供肉眼验收。
///
/// 用法：`flutter test tool/preview_page.dart`
/// 换图：`SHOT_IMG=/path/to.jpg flutter test tool/preview_page.dart`（文字块坐标
/// 要跟着量，脚本里那两个框是这张图上的实测值）
///
/// OCR 由 ML Kit 在端上跑，测试环境没有，所以这里的两个文字块是照着原图量出来的
/// 像素框（1600×2133），不是猜的：
///   * 中文行「哇，面条好长啊！」 x 243..860, y 1244..1337
///   * 英文行 "Wow, they are so long!" x 234..945, y 1391..1481
void main() {
  final imgPath = Platform.environment['SHOT_IMG'] ??
      'C:/Users/windows/.workbuddy/clipboard-images/clipboard-2026-12-03T14-27-46-956Z-869fa4c8.jpg';
  const w = 1600.0, h = 2133.0;

  ShotBlock block(double l, double t, double r, double b, String src, String mt) =>
      ShotBlock(
        src: src,
        mt: mt,
        left: l / w,
        top: t / h,
        width: (r - l) / w,
        height: (b - t) / h,
      );

  final zhLine = block(243, 1244, 860, 1337, '哇，面条好长啊！', '哇，面条好长啊！');
  final enLine =
      block(234, 1391, 945, 1481, 'Wow, they are so long!', 'Wow, they are so long!');

  testWidgets('dump page preview', (tester) async {
    await tester.runAsync(() async {
      final loader = FontLoader('PreviewCJK')
        ..addFont(Future.value(ByteData.view(
          File('C:/Windows/Fonts/Deng.ttf').readAsBytesSync().buffer,
        )));
      await loader.load();
      debugRenderFontFamily = 'PreviewCJK';

      final bytes = await File(imgPath).readAsBytes();
      await File('.tmp_shots/page_before.png').writeAsBytes(bytes);

      // 1) 只擦英文行：单看擦在「浅蓝菱格纸面」上的效果。
      final codec = await ui.instantiateImageCodec(bytes);
      final img = (await codec.getNextFrame()).image;
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      final px = Uint8List.fromList(
          data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      // ignore: invalid_use_of_visible_for_testing_member
      debugEraseBlock(px,
          imageW: img.width,
          imageH: img.height,
          rect: const ui.Rect.fromLTRB(234, 1391, 945, 1481));
      final dec = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          px, img.width, img.height, ui.PixelFormat.rgba8888, dec.complete);
      final erased = await dec.future;
      final png1 = await erased.toByteData(format: ui.ImageByteFormat.png);
      await File('.tmp_shots/page_erased_en.png')
          .writeAsBytes(png1!.buffer.asUint8List());

      // 2) 英译中：中文行原样保留（同一语言不重画），英文行换成中文。
      final toZh = await renderTranslatedShot(
        bytes: bytes,
        blocks: [
          zhLine,
          block(234, 1391, 945, 1481, 'Wow, they are so long!', '哇，它们好长啊！'),
        ],
        tgtLang: 'zh',
      );
      final zhPng = await encodeShotPng(toZh!);
      toZh.dispose();
      await File('.tmp_shots/page_after_zh.png').writeAsBytes(zhPng!);

      // 3) 中译英：英文行原样保留，中文行换成英文。
      final toEn = await renderTranslatedShot(
        bytes: bytes,
        blocks: [
          block(243, 1244, 860, 1337, '哇，面条好长啊！',
              'Wow, the noodles are so long!'),
          enLine,
        ],
        tgtLang: 'en',
      );
      final enPng = await encodeShotPng(toEn!);
      toEn.dispose();
      await File('.tmp_shots/page_after_en.png').writeAsBytes(enPng!);

      img.dispose();
      erased.dispose();
    });
  });
}
