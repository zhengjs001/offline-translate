import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/features/shared/proto_icon.dart';

/// 一次性图标导出器：把关于页 logo（aboutLogo）渲成 1024 PNG，
/// 再由 Python 缩放到各 density。用完即删，不进常规测试。
const _bg = Color(0xFFEAF6F4); // accentSoft(#2AA88F,10%) 叠白的等效实色

Widget _logo({required bool transparent}) {
  final svg = ProtoIcon.svg('aboutLogo').replaceAll('CURRENT_COLOR', '#2AA88F');
  return RepaintBoundary(
    key: const ValueKey('icon'),
    child: Container(
      width: 1024,
      height: 1024,
      color: transparent ? null : _bg,
      child: Center(
        // 关于页：96 容器内 46 图标 = 47.9%，图标沿用同一比例
        child: SvgPicture.string(svg, width: 491, height: 491),
      ),
    ),
  );
}

void main() {
  testWidgets('export icon 1024', (tester) async {
    tester.view.physicalSize = const Size(1024, 1024);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_logo(transparent: false));
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const ValueKey('icon')),
      matchesGoldenFile('_icon_src/ic_full_1024.png'),
    );

    await tester.pumpWidget(_logo(transparent: true));
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const ValueKey('icon')),
      matchesGoldenFile('_icon_src/ic_fg_1024.png'),
    );
  });
}
