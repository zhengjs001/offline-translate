// 语种栏「切换会闪」的回归护栏。
//
// 用户反馈原话：「源语言和目标语言 切换会闪。要固定住」。
// 根因不是动画：`_LangPill` 的宽度原本由文字撑开，「中文」约 28px、「English」
// 约 49px，而整行在 Column 里居中 —— 换语种 / 对调时两个胶囊一起左右移动，
// 看着就像闪了一下。
//
// 修法是把胶囊宽度写死（LangBar.pillWidth），文字在内部等比缩放。
// 下面三条断言守的是「位置和尺寸与文字内容无关」，不是某个具体像素值。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';

import 'support/zh_app.dart';

void main() {
  /// 把语种栏放进一个常见屏宽（390dp，iPhone 14 / 主流安卓）的居中列里，
  /// 和真实页面一样：`Column` 默认 crossAxisAlignment.center。
  Future<void> pumpBar(WidgetTester tester, String src, String tgt) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      zhApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 390 - 36, // 去掉左右 bodyPadH=18
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [LangBar(src: src, tgt: tgt, swappable: true)],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// 语种栏整行的实际宽度（外层 FittedBox 会收缩到内容宽度）。
  double barWidth(WidgetTester tester) {
    final box = find
        .descendant(of: find.byType(LangBar), matching: find.byType(FittedBox))
        .first;
    return tester.getSize(box).width;
  }

  testWidgets('胶囊宽度不随语种名长短变化', (tester) async {
    // 「中文 / English」和「中文 / 日语」的文字宽度差 20px 以上，
    // 修之前两次测量必然不等。
    await pumpBar(tester, '中文', 'English');
    final w1 = barWidth(tester);

    await pumpBar(tester, '中文', '日语');
    final w2 = barWidth(tester);

    await pumpBar(tester, '海地克里奥尔语', 'Haitian Creole');
    final w3 = barWidth(tester);

    expect(w2, closeTo(w1, 0.01), reason: '换目标语种后整行宽度变了 → 会左右跳');
    expect(w3, closeTo(w1, 0.01), reason: '超长语种名把整行撑开了');
    expect(w1, LangBar.pillWidth * 2 + 44 + 8, reason: '整行 = 两个胶囊 + 箭头热区 44 + 两处 4 间距');
  });

  testWidgets('对调后源/目标文字位置不动', (tester) async {
    await pumpBar(tester, '中文', 'English');
    final srcX = tester.getCenter(find.text('中文')).dx;
    final tgtX = tester.getCenter(find.text('English')).dx;

    // 对调：文字互换身份，位置必须原地不动。
    await pumpBar(tester, 'English', '中文');
    final srcX2 = tester.getCenter(find.text('English')).dx;
    final tgtX2 = tester.getCenter(find.text('中文')).dx;

    expect(srcX2, closeTo(srcX, 0.01), reason: 'English 换到左边后没有落在原位');
    expect(tgtX2, closeTo(tgtX, 0.01), reason: '中文 换到右边后没有落在原位');
  });

  testWidgets('超长语种名不溢出、不截断', (tester) async {
    await pumpBar(tester, '海地克里奥尔语', 'Haitian Creole');
    // 有 overflow 会在这里抛出（RenderFlex overflowed）。
    expect(tester.takeException(), isNull);
    // 长名字走等比缩小，所以整段文字必须完整落在语种栏内（而不是被裁掉一截）。
    final bar = tester.getRect(find.byType(LangBar));
    for (final label in ['海地克里奥尔语', 'Haitian Creole']) {
      final r = tester.getRect(find.text(label));
      expect(r.left, greaterThanOrEqualTo(bar.left), reason: '$label 超出左缘');
      expect(r.right, lessThanOrEqualTo(bar.right), reason: '$label 超出右缘');
    }
  });

  testWidgets('窄屏仍然整体缩放下，但不溢出', (tester) async {
    // 320dp 老机型：两个 128 胶囊 + 箭头 = 308 > 284 可用宽度，
    // 靠外层 FittedBox 等比缩小兜底，这一点改造前后都不能破。
    tester.view.physicalSize = const Size(320 * 2, 640 * 2);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      zhApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: const [LangBar(src: '中文', tgt: 'Portuguese', swappable: false)],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(barWidth(tester), lessThanOrEqualTo(320 - 36));
  });
}
