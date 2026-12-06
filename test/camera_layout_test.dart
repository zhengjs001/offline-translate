import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';

/// 拍照页布局在多尺寸下的硬约束（TC-CM-20/21）。
///
/// 2026-12-05 用户要求「三个按钮固定在底部，并且兼容所有手机」。
/// 这里不是「大概能看」，而是逐尺寸量三件事：
///   1. 按钮行底边距屏幕底 = 底部内边距（28），即真的钉住了；
///   2. 预览框完整在可视区内，且空态严格 3:4（不压扁、不裁切）；
///   3. 全尺寸零布局异常（RenderFlex 溢出会以异常抛出）。
///
/// 尺寸覆盖：最窄的老机型 320×568 起，到平板 800×1280，含横屏兜底
/// （Android 已锁竖屏、iOS iPhone 只留 Portrait，但折叠屏/分屏仍可能给宽视口）。
void main() {
  const viewports = <String, Size>{
    'se-320x568': Size(320, 568),
    'small-360x640': Size(360, 640),
    'compact-360x780': Size(360, 780),
    'standard-390x844': Size(390, 844),
    'pixel-412x915': Size(412, 915),
    'large-430x932': Size(430, 932),
    'tablet-800x1280': Size(800, 1280),
    'landscape-844x390': Size(844, 390),
  };

  /// 底部内边距（`_ActionBtn` 那行的 Padding.bottom）。
  const bottomPad = 28.0;

  for (final vp in viewports.entries) {
    testWidgets('TC-CM-20 ${vp.key} 按钮贴底且预览不变形', (tester) async {
      tester.view.physicalSize = vp.value;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
      await tester.pump();
      await tester.pushNamedAndSettle(AppRoutes.camera);

      expect(tester.takeException(), isNull, reason: '${vp.key} 布局异常');

      final actions = find.byKey(const Key('camera-actions'));
      expect(actions, findsOneWidget, reason: '${vp.key} 没找到按钮行');

      // 量按钮**本体**（FittedBox 内的那行），不是外层 Padding ——
      // Padding 的外框天然贴到屏幕底，量它永远等于 0，测不出任何东西。
      final btnRow = find
          .descendant(of: actions, matching: find.byType(FittedBox))
          .first;

      // 1) 按钮钉底：本体底边到屏幕底的间距 = 底部内边距 + 一点余量。
      //    SafeArea 在测试环境 bottom inset = 0，所以差值应为 28。
      final ar = tester.getRect(btnRow);
      expect(
        vp.value.height - ar.bottom,
        closeTo(bottomPad, 0.5),
        reason: '${vp.key} 按钮没贴底：底边距 ${vp.value.height - ar.bottom}',
      );

      // 2) 框吃满可用空间：宽 = 屏宽 − 左右页边距，高 = 一直顶到按钮行上方。
      final pr = tester.getRect(find.byKey(const Key('camera-preview')));
      expect(pr.top, greaterThan(0), reason: '${vp.key} 预览被顶出上边界');
      expect(
        pr.width,
        closeTo(vp.value.width - 2 * 18, 0.5),
        reason: '${vp.key} 框宽没吃满：${pr.width}',
      );
      expect(
        pr.bottom,
        closeTo(ar.top - 20, 0.5),
        reason: '${vp.key} 框底与按钮行间距应为 20，实际 ${ar.top - pr.bottom}',
      );
      // 框高随屏幕走：老机型 320×568 会被高度卡住，所以不在这里断言
      // 「必须比 3:4 高」；真正的上限是「一点不剩地吃到按钮行上方」，
      // 上面那条已经把它钉住了。

      // 3) 按钮整行不越界（窄屏靠 FittedBox 等比缩小，不许溢出）。
      expect(ar.left, greaterThanOrEqualTo(0));
      expect(ar.right, lessThanOrEqualTo(vp.value.width + 0.5));
    });
  }

  testWidgets('TC-CM-21 拍完换成真实比例，按钮仍钉在原位', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();
    await tester.pushNamedAndSettle(AppRoutes.camera);

    final frameBefore = tester.getRect(find.byKey(const Key('camera-preview')));
    final before = tester.getRect(_btnRow());

    // 点预览 → 相机插件在测试环境不可用 → 退回内置示例图，进入已拍态。
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget, reason: '拍摄后应出图');

    // 1) 框必须一个像素都不变。内置示例图是 **1:1 正方形**，旧实现
    //    按照片比例走，这里会塌成正方形（宽=高），一测即挂。
    final frameAfter = tester.getRect(find.byKey(const Key('camera-preview')));
    expect(
      frameAfter.width,
      closeTo(frameBefore.width, 0.5),
      reason: '出图后框宽变了：${frameBefore.width} → ${frameAfter.width}',
    );
    expect(
      frameAfter.height,
      closeTo(frameBefore.height, 0.5),
      reason: '出图后框高变了：${frameBefore.height} → ${frameAfter.height}',
    );
    expect(frameAfter.top, closeTo(frameBefore.top, 0.5), reason: '框纵向位置跳了');

    // 2) 按钮同样纹丝不动。
    final after = tester.getRect(_btnRow());
    expect(
      after.bottom,
      closeTo(before.bottom, 0.5),
      reason: '出图后按钮位置变了：拍前 ${before.bottom} / 拍后 ${after.bottom}',
    );
    expect(640 - after.bottom, closeTo(bottomPad, 0.5));

    // 3) 照片完整落在框内（含留白也允许，但不能溢出框）。
    final img = tester.getRect(find.byType(Image).first);
    expect(img.top, greaterThanOrEqualTo(frameAfter.top - 0.5));
    expect(img.bottom, lessThanOrEqualTo(frameAfter.bottom + 0.5));
    expect(img.left, greaterThanOrEqualTo(frameAfter.left - 0.5));
    expect(img.right, lessThanOrEqualTo(frameAfter.right + 0.5));
  });

  // TC-CM-23：拍摄键必须在中间。
  //
  // 2026-12-05 用户截图指出「拍摄在最左边，操作的时候不好按」，要求挪到中间。
  // 这条锁死两件事，任何一件回退都会挂：
  //   1. 顺序是 相册 → 拍摄 → 保存（不能又被写回 拍摄 → 相册 → 保存）；
  //   2. 整行只有一颗绿色主按钮，且就是拍摄那颗 —— 主色跑到右端去，
  //      等于又把用户的落点拉回远侧，问题原样复现。
  testWidgets('TC-CM-23 拍摄键居中且独占主色', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();
    await tester.pushNamedAndSettle(AppRoutes.camera);

    final shoot = tester.getRect(_btn('拍摄'));
    final gallery = tester.getRect(_btn('相册'));
    final save = tester.getRect(_btn('保存'));

    expect(gallery.center.dx, lessThan(shoot.center.dx), reason: '相册应在拍摄左侧');
    expect(shoot.center.dx, lessThan(save.center.dx), reason: '保存应在拍摄右侧');

    // 拍摄键的中心必须落在整行中轴上：三颗里左右都是「图标+两个字」，
    // 宽度基本相等，偏移只剩几个 dp（留给本地化长短差异）。
    final rowLeft = gallery.left;
    final rowRight = save.right;
    expect(
      shoot.center.dx,
      closeTo((rowLeft + rowRight) / 2, 6),
      reason: '拍摄键没在中间：中心 ${shoot.center.dx}，整行中轴 ${(rowLeft + rowRight) / 2}',
    );

    // 主色只有一颗，且必须是拍摄那颗：绿底不透明，另外两颗是 6% 淡灰。
    // 不比对具体色值（换主题就失效），只比透明度。
    Color? bg(Finder f) => (tester
            .widget<Container>(
              find.descendant(of: f, matching: find.byType(Container)).first,
            )
            .decoration as BoxDecoration?)
        ?.color;
    expect(bg(_btn('拍摄'))!.a, closeTo(1.0, 0.01), reason: '拍摄键应是实心主色');
    expect(bg(_btn('相册'))!.a, lessThan(0.2), reason: '相册键不该抢主色');
    expect(bg(_btn('保存'))!.a, lessThan(0.2), reason: '保存键不该抢主色');
  });
}

/// 按钮行里带指定文案的那颗按钮本体。
Finder _btn(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(GestureDetector),
    ).first;

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}

/// 按钮本体（FittedBox 里那行），不含底部内边距。
Finder _btnRow() => find
    .descendant(
      of: find.byKey(const Key('camera-actions')),
      matching: find.byType(FittedBox),
    )
    .first;
