// 面对面翻译改版的三态「真实渲染」出图。
//
// 不是手绘示意图：这里直接复用 App 的 ProtoTopNav / LangBar / Tokens，
// 由 Flutter 引擎真实排版并栅格化，输出与真机一致的像素。
//
// 出图命令：
//   flutter test --update-goldens test/face_preview_golden_test.dart
// 产物：test/goldens/face_{idle,recording,result}.png

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_scaffold.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';
import 'support/zh_app.dart';

/// 把系统中文字体注册成 Roboto（Flutter 默认族），否则测试环境里
/// 所有汉字都会渲染成方块，出的图没有任何参考价值。
Future<void> _loadCjkFont() async {
  final loader = FontLoader('Roboto');
  for (final name in ['Deng.ttf', 'Dengb.ttf']) {
    final f = File('C:/Windows/Fonts/$name');
    if (f.existsSync()) {
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
    }
  }
  await loader.load();

  // Material 图标字体同样要手动注册，否则任何 Icon 都会渲染成空心方块。
  final icons = File('D:/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf');
  if (icons.existsSync()) {
    final fl = FontLoader('MaterialIcons');
    fl.addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())));
    await fl.load();
  }
}

enum FacePreviewState { idle, starting, recording, result }

/// 面对面翻译页面在某个状态下的完整外观。
class FacePreview extends StatelessWidget {
  const FacePreview({super.key, required this.state});

  final FacePreviewState state;

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      backgroundColor: p.bg,
      body: Column(
        children: [
          ProtoTopNav(
            title: '面对面翻译',
            showConnBadge: true,
            connected: true,
            onBack: () async {},
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
              child: Column(
                children: [
                  const LangBar(src: '中文', tgt: 'English', swappable: true),
                  Expanded(child: _content(p)),
                  _bottom(p),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _content(Palette p) {
    switch (state) {
      case FacePreviewState.idle:
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 48, 20, 0),
          child: Align(
            alignment: Alignment.topCenter,
            child: Text(
              '点击下方麦克风，开始对话翻译',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: p.t3),
            ),
          ),
        );

      case FacePreviewState.starting:
        // 刚点开、还没说出第一个字：浮层里只放波纹，不能是空白 ——
        // 空白会让人以为麦克风没打开。
        return Stack(
          children: [
            Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 48, 20, 0),
                child: Text(
                  '点击下方麦克风，开始对话翻译',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: p.t3),
                ),
              ),
            ),
            Positioned.fill(
              child: ColoredBox(color: p.bg.withValues(alpha: 0.62)),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 12,
              child: _startingOverlay(p),
            ),
          ],
        );

      case FacePreviewState.recording:
        return Stack(
          children: [
            Align(
              alignment: Alignment.topCenter,
              child: _bubble(
                p,
                src: '这个能便宜一点吗？',
                mt: 'Could you make it a bit cheaper?',
              ),
            ),
            // 录音时内容压暗：视线只留在浮层和按钮上。
            Positioned.fill(
              child: ColoredBox(color: p.bg.withValues(alpha: 0.62)),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 12,
              child: _liveOverlay(p),
            ),
          ],
        );

      case FacePreviewState.result:
        return Align(
          alignment: Alignment.topCenter,
          child: _bubble(
            p,
            src: '我们下午三点在酒店大堂集合，然后一起去海边。',
            mt: 'Let us meet in the hotel lobby at 3 pm, then head to the beach together.',
          ),
        );
    }
  }

  Widget _bubble(Palette p, {required String src, required String mt}) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _speaker(p),
        const SizedBox(width: 10),
        Flexible(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: p.card,
              border: Border.all(color: p.line),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(src, style: TextStyle(fontSize: 14, height: 1.5, color: p.t1)),
                const SizedBox(height: 5),
                Text(mt, style: TextStyle(fontSize: 12.5, height: 1.45, color: p.t2)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _speaker(Palette p) =>
      SpeakCircle(size: 36, iconSize: 18, playing: false, p: p);

  /// 起步态浮层：还没有任何文字，只给居中的波纹 + 计时。
  /// 高度刻意与「一行文字」的录音态接近，避免出字瞬间浮层跳一下。
  Widget _startingOverlay(Palette p) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 宽度必须撑满卡片：否则 Stack 会收缩成波纹自身的宽度，
          // 右上角的计时就会贴着波纹，看起来像「…b0」。
          SizedBox(
            height: 32,
            width: double.infinity,
            child: Stack(
              alignment: Alignment.center,
              children: [
                _pulseBars(p),
                Positioned(
                  right: 0,
                  child: Text('00:00', style: TextStyle(fontSize: 12, color: p.t3)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '正在听…',
            style: TextStyle(fontSize: 14, height: 1.55, color: p.t3),
          ),
        ],
      ),
    );
  }

  /// 起步态波纹：中间最高、两侧递减并渐隐成淡点，比 5 根等高的 .waves
  /// 更像「在收音」，但仍是同一套圆角竖柱语言。
  Widget _pulseBars(Palette p) {
    const heights = [6.0, 13.0, 21.0, 30.0, 21.0, 13.0, 6.0];
    const alphas = [0.28, 0.5, 0.75, 1.0, 0.75, 0.5, 0.28];
    return SizedBox(
      height: 32,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < heights.length; i++)
            Container(
              width: 3.5,
              height: heights[i],
              margin: const EdgeInsets.symmetric(horizontal: 2.5),
              decoration: BoxDecoration(
                color: p.accent.withValues(alpha: alphas[i]),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    );
  }

  /// 录音中的浮层：波形 + 边说边出的文字 + 计时。
  Widget _liveOverlay(Palette p) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _bars(p),
              const Spacer(),
              Text('00:19', style: TextStyle(fontSize: 12, color: p.t3)),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            '我们下午三点在酒店大堂集合，然后一起去海边。',
            style: TextStyle(fontSize: 14, height: 1.55, color: p.t1),
          ),
        ],
      ),
    );
  }

  /// 原型 .waves：5 根圆角竖柱。
  Widget _bars(Palette p) {
    const heights = [10.0, 18.0, 14.0, 20.0, 10.0];
    return SizedBox(
      height: 20,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (final h in heights)
            Container(
              width: 3,
              height: h,
              margin: const EdgeInsets.symmetric(horizontal: 1.5),
              decoration: BoxDecoration(
                color: p.accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    );
  }

  Widget _bottom(Palette p) {
    if (state == FacePreviewState.recording || state == FacePreviewState.starting) {
      return Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 28),
        child: SizedBox(
          height: 52,
          child: Container(
            decoration: BoxDecoration(
              color: p.accent,
              borderRadius: BorderRadius.circular(18),
            ),
            alignment: Alignment.center,
            child: const Text(
              '点击翻译',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Colors.white),
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 28),
      child: Row(
        children: [
          Expanded(child: _micCard(p, '中文')),
          const SizedBox(width: 14),
          Expanded(child: _micCard(p, 'English')),
        ],
      ),
    );
  }

  Widget _micCard(Palette p, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 10),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          ProtoIconWidget('mic', size: 24, color: p.accent),
          const SizedBox(height: 8),
          Text(
            label,
            style: TextStyle(fontSize: 11.5, color: p.t2),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

Widget _app(FacePreviewState state) {
  // 宣传图固定中文：SDK 的文案跟随宿主 locale，不钉住的话基线图会整片糊掉。
  return zhApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      fontFamily: 'Roboto',
      brightness: Brightness.light,
      useMaterial3: false,
      scaffoldBackgroundColor: Tokens.lightBg,
    ),
    home: FacePreview(state: state),
  );
}

void main() {
  setUpAll(_loadCjkFont);

  Future<void> shoot(WidgetTester tester, FacePreviewState state, String file) async {
    tester.view.physicalSize = const Size(786, 1704); // 393x852 @2x
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(state));
    await tester.pumpAndSettle();
    // 图标是 flutter_svg 矢量，解码是异步的：不让它跑完就截图，
    // 全屏图标都会变成方块占位。
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(FacePreview),
      matchesGoldenFile('goldens/$file'),
    );
  }

  testWidgets('idle', (t) => shoot(t, FacePreviewState.idle, 'face_idle.png'));
  testWidgets('starting', (t) => shoot(t, FacePreviewState.starting, 'face_starting.png'));
  testWidgets('recording', (t) => shoot(t, FacePreviewState.recording, 'face_recording.png'));
  testWidgets('result', (t) => shoot(t, FacePreviewState.result, 'face_result.png'));
}
