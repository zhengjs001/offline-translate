import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/features/camera/camera_flip.dart';

/// 「看原图 / 看译文」切换不闪的回归（TC-CM-22）。
///
/// 用户反馈：点右上角「看原图」，图片老是闪一下。
/// 根因是旧实现用 `AnimatedCrossFade`，原图那张要等**第一次切换**才挂进树里，
/// 那一帧得先解码 → 白帧。
///
/// 这里不测「像素长得像不像」，测的是**结构上的保证**：
/// 无论动画进行到哪一帧，底层原图都在（恒不透明），所以画面永远不空。
void main() {
  // 1×1 透明 PNG，够 Image.memory 跑完解码流程。
  const png1x1 =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

  Uint8List bytes() => base64Decode(png1x1);

  /// 译文层要的是已经合成好的位图，不是编码后的字节。
  ///
  /// `decodeImageFromPixels` 的回调要等 engine 回消息，FakeAsync 里不会自己
  /// 跑，所以必须包在 `runAsync` 里。
  Future<ui.Image> makeImage(WidgetTester tester) async {
    final img = await tester.runAsync(() async {
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        Uint8List.fromList([255, 255, 255, 255]),
        1,
        1,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      return completer.future;
    });
    return img!;
  }

  Widget host({required bool showOrigin, required ui.Image translated}) {
    return MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 300,
            height: 400,
            child: CameraFlip(
              origin: bytes(),
              translated: translated,
              showOrigin: showOrigin,
            ),
          ),
        ),
      ),
    );
  }

  /// 读当前**实际**透明度（AnimatedOpacity 的对外属性是目标值，不是当前值）。
  double fade(WidgetTester tester) {
    final ft = tester.widget<FadeTransition>(
      find.descendant(
        of: find.byType(AnimatedOpacity),
        matching: find.byType(FadeTransition),
      ).first,
    );
    return ft.opacity.value;
  }

  testWidgets('TC-CM-22 两张图一开始就都在，切换只动透明度', (tester) async {
    final translated = await makeImage(tester);
    addTearDown(translated.dispose);
    await tester.pumpWidget(host(showOrigin: false, translated: translated));
    await tester.pump();

    // 初始态两张图就必须都已挂载 —— 这正是「不闪」的前提。
    expect(find.byKey(const Key('camera-origin')), findsOneWidget);
    expect(find.byKey(const Key('camera-translated')), findsOneWidget);
    expect(fade(tester), 1.0, reason: '初始应显示译文层');
  });

  testWidgets('TC-CM-22b 切换过程中原图层始终在，不存在白帧', (tester) async {
    final translated = await makeImage(tester);
    addTearDown(translated.dispose);
    await tester.pumpWidget(host(showOrigin: false, translated: translated));
    await tester.pump();

    await tester.pumpWidget(host(showOrigin: true, translated: translated));
    await tester.pump(); // 动画起帧

    // 逐帧检查：中间任意时刻都必须有图可见。
    for (final step in [0, 30, 60, 90, 120]) {
      if (step > 0) await tester.pump(Duration(milliseconds: step == 30 ? 30 : 30));
      final o = fade(tester);
      expect(o, inInclusiveRange(0.0, 1.0));
      // 底层原图恒在，所以哪怕译文层已经全透明，画面里仍有完整的一张图。
      expect(
        find.byKey(const Key('camera-origin')),
        findsOneWidget,
        reason: '切换第 ${step}ms 原图层不见了 —— 会出现白帧',
      );
    }

    await tester.pumpAndSettle();
    expect(fade(tester), 0.0, reason: '切到原图后译文层应完全透明');
    expect(find.byKey(const Key('camera-origin')), findsOneWidget);
    expect(find.byKey(const Key('camera-translated')), findsOneWidget,
        reason: '切走后译文图也要留在树里，否则切回来又得重新解码');
  });

  testWidgets('TC-CM-22c 切回译文：透明度回到 1 且不重建', (tester) async {
    final translated = await makeImage(tester);
    addTearDown(translated.dispose);
    await tester.pumpWidget(host(showOrigin: true, translated: translated));
    await tester.pumpAndSettle();
    expect(fade(tester), 0.0);

    await tester.pumpWidget(host(showOrigin: false, translated: translated));
    await tester.pumpAndSettle();

    expect(fade(tester), 1.0);
    expect(find.byKey(const Key('camera-origin')), findsOneWidget);
    expect(find.byKey(const Key('camera-translated')), findsOneWidget);
  });

  testWidgets('TC-CM-27 两张图都铺满（cover），不得在两侧留白边', (tester) async {
    // 用户实测：竖拍照片拍完全缩了一圈，左右各一条空白，和取景时看到的不一样。
    // contain 会把整张图缩进框里，cover 才是"铺满、和取景同构图"。
    final translated = await makeImage(tester);
    addTearDown(translated.dispose);
    await tester.pumpWidget(host(showOrigin: false, translated: translated));
    await tester.pump();

    // 原图走 Image.memory，译文走 RawImage（已经合成好的位图，不必再解一次
    // PNG）。两者是不同 widget 类型，只能分开取。
    final origin = tester.widget<Image>(find.byKey(const Key('camera-origin')));
    expect(origin.fit, BoxFit.cover, reason: '原图用 contain 会在竖图两侧露白边');
    final rendered =
        tester.widget<RawImage>(find.byKey(const Key('camera-translated')));
    expect(rendered.fit, BoxFit.cover, reason: '译文图必须和原图同口径，否则切换会跳');
  });
}
