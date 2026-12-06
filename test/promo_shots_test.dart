import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/promo_shots.dart';

/// 只用于生成**商店宣传图**的渲染脚本（不参与常规回归）：
///
/// ```
/// flutter test test/promo_shots_test.dart --update-goldens --dart-define=PROMO_SHOTS=1
/// ```
///
/// 输出的 PNG 落在 `../.shots/promo_*.png`（1290×2792），再由
/// `.tmp_shots/make_store_shots_v4.py` 拼成各国商店要求的尺寸。
///
/// 为什么要走测试渲染而不是真机截屏：同声听译 / 面对面必须先连蓝牙外设 + 下好
/// ASR/TTS 包才进得去，真机上只能截到空态。这里把门控与示例对话由
/// `lib/core/promo_shots.dart` 的编译期开关放行，用同一套 Widget 渲染，
/// 像素与真机一致（同一引擎、同一字体）。
///
/// 中文字形：测试引擎默认字体是豆腐块占位，必须自己灌一份真中文字体；
/// 灌到 `Roboto` 这个名字下，Material 的默认 TextStyle 就会直接命中它。
void main() {
  const fonts = [
    r'C:\Windows\Fonts\msyh.ttc',
    r'C:\Windows\Fonts\msyhbd.ttc',
    r'C:\Windows\Fonts\simhei.ttf',
  ];

  setUpAll(() async {
    for (final path in fonts) {
      final f = File(path);
      if (!f.existsSync()) continue;
      final loader = FontLoader('Roboto')
        ..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
    }
  });

  for (final (name, route) in [
    ('listen', AppRoutes.listen),
    ('face', AppRoutes.face),
  ]) {
    testWidgets(
      'promo: $name',
      // 本文件是**出图脚本**，不是回归用例：不带 --dart-define=PROMO_SHOTS=true
      // 时门控不放行，只能渲染成空态，与商店图基线（带示例对话）必然对不上，
      // 常规 `flutter test` 会误报失败。只有显式出图时才真跑。
      skip: !kPromoShots,
      (tester) async {
        // 逻辑视口 390×844（与原型一致），dpr 取到 1290 像素宽
        const dpr = 1290 / 390;
        tester.view.physicalSize = const Size(1290, 2792);
        tester.view.devicePixelRatio = dpr;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
        await tester.pump();

        final navigator =
            (tester.element(find.byType(Navigator)) as StatefulElement).state
                as NavigatorState;
        navigator.pushNamed(route);
        await tester.pumpAndSettle();

        await expectLater(
          find.byType(OfflineTranslateApp),
          matchesGoldenFile('../.shots/promo_$name.png'),
        );
      },
    );
  }
}
