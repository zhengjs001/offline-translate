import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_scaffold.dart';

/// 顶栏返回键的触控回归。
///
/// 真机反馈：左上角返回「特别不好点」—— 旧命中区只有那颗 32×32 的箭头方块，
/// 箭头本身才 18px。现在视觉尺寸不变，另外叠一层 48×48 热区（向留白扩 8px），
/// 且不能把顶栏撑高、把标题挤走。
void main() {
  tearDown(KunjingAiTranslateKit.resetAppearance);

  Finder backIcon() =>
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back');

  Future<bool Function()> pumpNav(WidgetTester tester, KunjingAiTopNav mode) async {
    var tapped = false;
    KunjingAiTranslateKit.configure(chrome: KunjingAiChrome(topNav: mode));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ProtoTopNav(
          title: '拍照翻译',
          from: 'camera',
          onBack: () async => tapped = true,
        ),
      ),
    ));
    await tester.pump();
    return () => tapped;
  }

  testWidgets('minimal：视觉 32×32、顶栏仍是 50 高，热区可点到箭头左侧', (tester) async {
    final tapped = await pumpNav(tester, KunjingAiTopNav.minimal);

    final icon = tester.getRect(backIcon());
    expect(icon.width, 32, reason: '视觉仍是原来的 32 方块');
    expect(tester.getSize(find.byType(ProtoTopNav)).height, 50);

    // 旧 32 方块左边缘在 x=16；点它左边 3px（x=13）旧实现打不到。
    await tester.tapAt(Offset(icon.left - 3, icon.center.dy));
    await tester.pump();
    expect(tapped(), isTrue, reason: '热区要覆盖箭头左侧留白，不能再只认 32 方块');
  });

  testWidgets('normal：方块高度不变，上沿留白也纳入命中区', (tester) async {
    final tapped = await pumpNav(tester, KunjingAiTopNav.normal);

    final icon = tester.getRect(backIcon());
    expect(
      tester.getSize(find.byType(ProtoTopNav)).height,
      greaterThan(90),
      reason: '保持原有 52 + 32 + 10 的顶栏高度，不因热区变大而撑高',
    );
    // 方块上沿 y=52；点上方 6px（y=46）旧实现打不到。
    await tester.tapAt(Offset(icon.center.dx, 46));
    await tester.pump();
    expect(tapped(), isTrue);
  });
}
