import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/history/history_detail_page.dart';

/// 拍照记录详情里「拍照前 / 拍照后」两张图必须完整显示（不被裁切）。
///
/// 真实故障：图框写死 `AspectRatio(4/3)` + `BoxFit.cover`。相机出图并不是精确
/// 4:3(实测约 4:3.2)，`cover` 于是把上下各裁掉一条 —— 画面最上面那行字首当其冲，
/// 原图与译图的顶部字幕都被切掉半行，用户看到的就是「没有全部显示」。
///
/// 修法：比例取图片自身宽高比。存档里有 `imageW/imageH` 就同步用（打开即正确），
/// 老存档没有才去解码读尺寸。这里两条路径都覆盖。
void main() {
  // 1×1 真 PNG：够过 `existsSync` 与解码，画面尺寸由 entry.imageW/H 决定。
  final pngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );

  late Directory tmp;
  late String imgPath;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('yileme_shot_fit');
    imgPath = '${tmp.path}/before.png';
    File(imgPath).writeAsBytesSync(pngBytes);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// 打开详情页，返回页面上所有图框的比例（按出现顺序：拍照前、拍照后）。
  Future<List<double>> openDetail(WidgetTester tester, HistoryEntry entry) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()..prepareReady();
    state.addHistory(entry);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(entry.summary).first);
    await tester.pumpAndSettle();
    expect(find.byType(HistoryDetailPage), findsOneWidget);

    // 老存档没有宽高时需要解码才能拿到比例：给它一点真实异步时间。
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }

    final frame = find.ancestor(
      of: find.byType(Image),
      matching: find.byType(AspectRatio),
    );
    return tester.widgetList<AspectRatio>(frame).map((w) => w.aspectRatio).toList();
  }

  HistoryEntry cam({
    int imageW = 0,
    int imageH = 0,
    String? rendered,
  }) =>
      HistoryEntry(
        type: '拍照翻译',
        summary: '拍照翻译 · English→中文',
        meta: '3 句 · 23:22',
        // 刻意用短句：测试字体是等宽方块，长句会把胶囊撑出 Row（与本用例无关）。
        src: 'Ready?',
        mt: '准备？',
        key: 'cam-fit',
        srcLang: 'en',
        tgtLang: 'zh',
        imagePath: imgPath,
        renderedPath: rendered,
        imageW: imageW,
        imageH: imageH,
      );

  testWidgets('存档记了尺寸：图框按真实比例，不再是写死的 4:3', (tester) async {
    // 4:3 是 1.3333；这里给一个明显不同的 5:4，旧实现会裁掉上下各一条。
    final ratios = await openDetail(tester, cam(imageW: 1000, imageH: 800));
    expect(ratios, isNotEmpty);
    expect(ratios.first, closeTo(1.25, 0.001),
        reason: '写死 4:3 + cover 会把图裁掉一块，顶部字幕就不完整了');
    expect(ratios.first, isNot(closeTo(4 / 3, 0.001)));
  });

  testWidgets('译图也有自己的图框，比例同样取自存档', (tester) async {
    final rendered = '${tmp.path}/after.png';
    File(rendered).writeAsBytesSync(pngBytes);
    final ratios = await openDetail(
      tester,
      cam(imageW: 1600, imageH: 1000, rendered: rendered),
    );
    expect(ratios.length, greaterThanOrEqualTo(2), reason: '原图与译图各一个图框');
    for (final r in ratios) {
      expect(r, closeTo(1.6, 0.001), reason: '1600×1000；两张图同源，比例应一致');
    }
  });

  testWidgets('老存档没记尺寸：从图片本身读出比例', (tester) async {
    // 1×1 的图 → 比例 1.0，与默认 4:3 明显不同，能证明确实读了图而不是走了兜底。
    final ratios = await openDetail(tester, cam());
    expect(ratios, isNotEmpty);
    expect(ratios.first, closeTo(1.0, 0.001),
        reason: '没有 imageW/H 时必须解码取真实比例，不能一直用 4:3 兜底');
  });
}
