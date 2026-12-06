import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/features/camera/scan_progress.dart';

/// 拍照 → 译图之间那段「自上而下扫描」的回归（TC-CM-24）。
///
/// 用户要求的是「说明 APP 在干活」的动效，所以这里守四条**观感**约束，
/// 而不是像素：
///   1. 识别很快时不闪（延迟 250ms 才出现）；
///   2. 出现后匀速无限循环，不会扫到一半停住；
///   3. 结束时淡出而不是硬消失（否则译图会被"闪一下"才接上）；
///   4. 只扫照片**实际绘制矩形**，不横穿 contain 的留白。
void main() {
  Widget host({
    required bool active,
    Size? imageSize,
    Size box = const Size(360, 600),
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            // 锚点：量扫描层位置时取相对坐标，别把自己钉在默认 800×600 屏幕的
            // 居中位置（绝对 left 会带上 Center 的偏移）。
            key: const Key('scan-host'),
            width: box.width,
            height: box.height,
            child: ScanProgress(active: active, imageSize: imageSize),
          ),
        ),
      ),
    );
  }

  /// 目标透明度（`AnimatedOpacity.opacity` 是目标值，判断"该不该显示"用它）。
  double target(WidgetTester tester) =>
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;

  /// 当前实际透明度（判淡出进行到哪了）。
  double fade(WidgetTester tester) => tester
      .widget<FadeTransition>(
        find.descendant(
          of: find.byType(AnimatedOpacity),
          matching: find.byType(FadeTransition),
        ).first,
      )
      .opacity
      .value;

  testWidgets('TC-CM-24a 不 active 时完全不显示', (tester) async {
    await tester.pumpWidget(host(active: false, imageSize: const Size(600, 1200)));
    await tester.pump();

    expect(target(tester), 0.0);
    expect(fade(tester), 0.0);
  });

  testWidgets('TC-CM-24b 出现有 250ms 延迟，避免快速识别时闪一下', (tester) async {
    await tester.pumpWidget(host(active: true, imageSize: const Size(600, 1200)));

    await tester.pump(const Duration(milliseconds: 200));
    expect(target(tester), 0.0, reason: '200ms 时还不该露面');

    await tester.pump(const Duration(milliseconds: 60));
    expect(target(tester), 1.0, reason: '250ms 后应开始显示');

    // 出现之后线一直在走（无限循环），不会停在某个位置。
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    expect(target(tester), 1.0);
  });

  testWidgets('TC-CM-24c 识别比延迟还快时全程不闪', (tester) async {
    await tester.pumpWidget(host(active: true, imageSize: const Size(600, 1200)));
    await tester.pump(const Duration(milliseconds: 100));

    // 100ms 就出结果了 —— 用户根本不该看到任何扫描。
    await tester.pumpWidget(host(active: false, imageSize: const Size(600, 1200)));
    expect(target(tester), 0.0, reason: '没露面就结束，不该再补一次淡入');
    await tester.pump(const Duration(milliseconds: 400));
    expect(target(tester), 0.0);
  });

  testWidgets('TC-CM-24d 结束是 180ms 淡出，不硬切', (tester) async {
    await tester.pumpWidget(host(active: true, imageSize: const Size(600, 1200)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(target(tester), 1.0);
    // 目标值 250ms 就变了，透明度的淡入还要再走 180ms。
    await tester.pump(const Duration(milliseconds: 200));
    expect(fade(tester), 1.0);

    await tester.pumpWidget(host(active: false, imageSize: const Size(600, 1200)));
    await tester.pump(const Duration(milliseconds: 90));
    final mid = fade(tester);
    expect(mid, inExclusiveRange(0.0, 1.0), reason: '中途应停在半透明，实际 $mid');

    await tester.pump(const Duration(milliseconds: 120));
    expect(fade(tester), 0.0, reason: '180ms 后应完全淡出');
  });

  testWidgets('TC-CM-24e 只盖照片实际矩形，不扫 contain 留白', (tester) async {
    // 360×600 的框放 600×1200 的竖图：contain 后是 300×600，左右各留 30。
    await tester.pumpWidget(
      host(active: true, imageSize: const Size(600, 1200), box: const Size(360, 600)),
    );
    await tester.pump();

    final r = tester.getRect(find.byKey(const Key('scan-layer')));
    final box = tester.getRect(find.byKey(const Key('scan-host')));
    expect(r.width, closeTo(300, 0.5), reason: '扫描层宽度应等于照片绘制宽度');
    expect(r.height, closeTo(600, 0.5));
    expect(r.left - box.left, closeTo(30, 0.5), reason: '留白不该被扫到');
  });

  testWidgets('TC-CM-24f 没有图片尺寸时退化为整框', (tester) async {
    // 示例图降级态（桌面 / 无相机）：没有像素尺寸，就铺满整框。
    await tester.pumpWidget(host(active: true, box: const Size(360, 600)));
    await tester.pump();

    final r = tester.getRect(find.byKey(const Key('scan-layer')));
    expect(r.width, closeTo(360, 0.5));
    expect(r.height, closeTo(600, 0.5));
  });
}
