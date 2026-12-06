import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_render.dart';

/// 拍照翻译「原地替换」的肉眼验收脚本，输出到 `.tmp_shots/`：
///
/// * `preview_before.png` —— 原图
/// * `preview_erased.png` —— 只擦不画，单独看擦除质量（有没有残影 / 补丁边）
/// * `preview_after.png`  —— 擦除 + 译文
///
/// 用法：`flutter test tool/preview_shot_render.dart`
///
/// 放在 `tool/` 而不是 `test/`：`flutter test` 只扫 `test/`，这样它不会被
/// 全量测试带跑一遍。测试环境默认字体的每个字形都是实心方块（goldens 里那个
/// 黑条就是这么来的），所以这里显式装一个系统中文字体，才看得到真机的样子。
void main() {
  testWidgets('dump preview', (tester) async {
    await tester.runAsync(() async {
      final loader = FontLoader('PreviewCJK')
        ..addFont(Future.value(ByteData.view(
          File('C:/Windows/Fonts/Deng.ttf').readAsBytesSync().buffer,
        )));
      await loader.load();
      debugRenderFontFamily = 'PreviewCJK';

      final bytes = await File('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg').readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final img = (await codec.getNextFrame()).image;
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      final px = Uint8List.fromList(
          data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));

      // 只擦不画，单看擦除质量。
      // ignore: invalid_use_of_visible_for_testing_member
      debugEraseBlock(px,
          imageW: img.width,
          imageH: img.height,
          rect: const ui.Rect.fromLTRB(354, 268, 546, 324));
      final dec = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          px, img.width, img.height, ui.PixelFormat.rgba8888, dec.complete);
      final erased = await dec.future;
      final png1 = await erased.toByteData(format: ui.ImageByteFormat.png);
      await File('.tmp_shots/preview_erased.png')
          .writeAsBytes(png1!.buffer.asUint8List());

      // 擦除 + 译文。
      final rendered = await renderTranslatedShot(
        bytes: bytes,
        blocks: const [
          ShotBlock(
            src: 'No Smoking',
            mt: '禁止吸烟',
            left: 354 / 720,
            top: 268 / 720,
            width: 192 / 720,
            height: 56 / 720,
          ),
        ],
        tgtLang: 'zh',
      );
      final afterPng = await encodeShotPng(rendered!);
      rendered.dispose();
      await File('.tmp_shots/preview_after.png').writeAsBytes(afterPng!);

      // 不改动的原图，拼对比用。
      await File('.tmp_shots/preview_before.png').writeAsBytes(bytes);

      img.dispose();
      erased.dispose();
    });
  });
}
