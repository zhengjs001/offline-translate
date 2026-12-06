import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/shot_layout.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// W11 拍照叠加的几何换算回归。
///
/// 这几条是「换个机型胶囊就飘」的根因所在：留白换算、边界翻转、块数裁剪。
void main() {
  group('containRect：BoxFit.contain 的实际绘制矩形', () {
    test('宽图放方框：左右留白，上下贴边', () {
      final r = ShotLayout.containRect(image: const Size(100, 100), box: const Size(200, 100));
      expect(r.left, 50);
      expect(r.top, 0);
      expect(r.width, 100);
      expect(r.height, 100);
    });

    test('宽图放窄框：上下留白', () {
      final r = ShotLayout.containRect(image: const Size(200, 100), box: const Size(100, 100));
      expect(r.left, 0);
      expect(r.top, 25);
      expect(r.width, 100);
      expect(r.height, 50);
    });

    test('同比例：铺满、无留白', () {
      final r = ShotLayout.containRect(image: const Size(300, 400), box: const Size(150, 200));
      expect(r, const Rect.fromLTWH(0, 0, 150, 200));
    });

    test('任一维度非正：返回 Rect.zero（调用方据此跳过叠加）', () {
      expect(ShotLayout.containRect(image: Size.zero, box: const Size(100, 100)), Rect.zero);
      expect(ShotLayout.containRect(image: const Size(100, 100), box: Size.zero), Rect.zero);
    });
  });

  group('blockRect：归一化包围盒 → 容器坐标', () {
    test('按图片矩形而不是容器矩形换算', () {
      const imageRect = Rect.fromLTWH(50, 0, 100, 100);
      final r = ShotLayout.blockRect(
        left: 0.1, top: 0.2, width: 0.5, height: 0.3,
        imageRect: imageRect,
      );
      expect(r.left, 60); // 50 + 0.1*100
      expect(r.top, 20);
      expect(r.width, 50);
      expect(r.height, 30);
    });
  });

  group('pillRect：贴在块上方，放不下就翻到下方', () {
    const bounds = Rect.fromLTWH(0, 0, 200, 200);
    const pill = Size(60, 20);

    test('空间充足：居于块中心正上方', () {
      final r = ShotLayout.pillRect(
        block: const Rect.fromLTWH(100, 100, 50, 20),
        pill: pill,
        bounds: bounds,
      );
      expect(r.left, 95); // 125 - 30
      expect(r.top, 78); // 100 - 20 - 2
    });

    test('上方越界：翻到块下方', () {
      final r = ShotLayout.pillRect(
        block: const Rect.fromLTWH(100, 5, 50, 20),
        pill: pill,
        bounds: bounds,
      );
      expect(r.top, 27); // 25 + 2
    });

    test('上下都放不下：压在块内顶部并夹在边界内', () {
      final r = ShotLayout.pillRect(
        block: const Rect.fromLTWH(100, 10, 50, 190),
        pill: pill,
        bounds: bounds,
      );
      expect(r.top, 10);
      expect(r.bottom, lessThanOrEqualTo(bounds.bottom));
    });

    test('贴右边缘：水平方向被夹回可视区', () {
      final r = ShotLayout.pillRect(
        block: const Rect.fromLTWH(190, 100, 10, 20),
        pill: pill,
        bounds: bounds,
      );
      expect(r.right, lessThanOrEqualTo(bounds.right));
      expect(r.left, 140); // 200 - 60
    });
  });

  group('pickBlocks：过滤与裁剪', () {
    OcrBlock b(String t, double w, double h) => OcrBlock(text: t, left: 0, top: 0, width: w, height: h);

    test('过滤空文本与过小的块', () {
      final out = ShotLayout.pickBlocks([
        b('hello', 0.3, 0.1),
        b('   ', 0.3, 0.1),
        b('.', 0.01, 0.01), // 面积 0.0001 < 0.003
      ]);
      expect(out.map((e) => e.text), ['hello']);
    });

    test('超过上限按面积取最大的，但保持原顺序', () {
      final blocks = [
        b('small-top', 0.05, 0.1),
        b('big-mid', 0.6, 0.2),
        b('mid', 0.2, 0.1),
      ];
      final out = ShotLayout.pickBlocks(blocks, max: 2);
      expect(out.map((e) => e.text), ['big-mid', 'mid']);
    });

    test('不超过上限时原样返回', () {
      final blocks = [b('a', 0.2, 0.1), b('b', 0.2, 0.1)];
      expect(ShotLayout.pickBlocks(blocks, max: 6).length, 2);
    });
  });
}
