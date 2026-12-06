import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/features/listen/listen_controls.dart';

/// 听译底部按钮的状态映射。
///
/// 为什么单独测这个：整页要麦克风、ASR、TTS 三个插件才跑得起来，测试环境
/// 搭不出（`AudioPlayer()` 一构造就会碰 audioplayers 的 global 通道）。
/// 但「按下去之后变成什么」是这次改动最容易写反的地方 —— 录音中必须显示
/// 暂停图标，暂停时必须显示三角，写反了用户会以为自己点错了。
void main() {
  group('待机', () {
    test('话筒 + 交给调用方的 ASR 提示键', () {
      final c = listenControl('idle', idleLabelKey: 'listen.start');
      expect(c.icon, 'mic');
      expect(c.labelKey, 'listen.start');
      expect(c.showTimer, isFalse);
      expect(c.timerRunning, isFalse);
    });

    test('ASR 未就绪时文案跟着换，按钮形态不变', () {
      final c = listenControl('idle', idleLabelKey: 'listen.asrMissing');
      expect(c.icon, 'mic');
      expect(c.labelKey, 'listen.asrMissing');
    });
  });

  group('录音中', () {
    test('双竖线图标 + 暂停文案', () {
      final c = listenControl('recording', idleLabelKey: 'listen.start');
      expect(c.icon, 'pause');
      expect(c.labelKey, 'listen.pause');
    });

    test('显示计时，且计时在走', () {
      final c = listenControl('recording', idleLabelKey: 'listen.start');
      expect(c.showTimer, isTrue);
      expect(c.timerRunning, isTrue);
    });
  });

  group('已暂停', () {
    test('三角图标 + 继续文案', () {
      final c = listenControl('paused', idleLabelKey: 'listen.start');
      expect(c.icon, 'play');
      expect(c.labelKey, 'listen.resume');
    });

    test('计时行还在，但不再走 —— 表盘是「真正收音时长」', () {
      final c = listenControl('paused', idleLabelKey: 'listen.start');
      expect(c.showTimer, isTrue);
      expect(c.timerRunning, isFalse);
    });
  });

  test('未知状态回退到待机形态，不会画出空图标', () {
    final c = listenControl('processing', idleLabelKey: 'listen.start');
    expect(c.icon, 'mic');
    expect(c.labelKey, 'listen.start');
    expect(c.showTimer, isFalse);
  });

  test('录音中与已暂停必须是不同的图标和文案', () {
    final rec = listenControl('recording', idleLabelKey: 'listen.start');
    final pse = listenControl('paused', idleLabelKey: 'listen.start');
    expect(rec.icon, isNot(pse.icon));
    expect(rec.labelKey, isNot(pse.labelKey));
  });

  /// 加载环的动画曲线。纯函数，能在这里钉死数值关系，不用起整页。
  group('加载环动画', () {
    test('环的外径 = 按钮 + 两侧各 6，且描边半径要能让环完整落在 76 里', () {
      expect(ListenControl.ringDiameter, 76);
      // 外径 76 = 半径 38；描边 2.5 只有一半在外侧，所以中心线在 36.75。
      expect(
        ListenControl.ringRadius + ListenControl.ringStroke / 2,
        closeTo(ListenControl.ringDiameter / 2, 1e-9),
        reason: '环会画到 76 之外，和旁边内容打架',
      );
    });

    test('旋转角一周走满 2π，且超范围自动取小数部分', () {
      expect(ListenControl.ringAngle(0), closeTo(0, 1e-9));
      expect(ListenControl.ringAngle(0.25), closeTo(math.pi / 2, 1e-9));
      expect(ListenControl.ringAngle(1), closeTo(0, 1e-9), reason: '转满一圈必须回到起点，否则每圈都跳一下');
      expect(ListenControl.ringAngle(1.5), closeTo(math.pi, 1e-9));
    });

    test('话筒呼吸只在 0.5~1.0 之间，且首尾接得上', () {
      var min = 1.0;
      var max = 0.0;
      for (var i = 0; i <= 100; i++) {
        final v = ListenControl.pulseOpacity(i / 100);
        min = math.min(min, v);
        max = math.max(max, v);
      }
      expect(min, closeTo(0.5, 0.02));
      expect(max, closeTo(1.0, 0.02));
      // 首尾同值才不会在循环处闪一下。
      expect(
        ListenControl.pulseOpacity(0),
        closeTo(ListenControl.pulseOpacity(1), 1e-9),
      );
    });
  });

  /// 中英字典是私有字段，这里直接读源文件数出现次数。
  ///
  /// 抓的是「只加了中文忘了英文」—— 用户明确要求过切到英文界面时文案也要跟着变，
  /// 而这类遗漏在中文环境下完全看不出来。
  group('中英文案', () {
    final src = File('packages/kunjingai_offline_translate/lib/src/core/l10n/app_strings.dart').readAsStringSync();

    for (final key in ['listen.start', 'listen.pause', 'listen.resume']) {
      test('$key 中英各一条', () {
        final hits = RegExp("'$key'\\s*:").allMatches(src).length;
        expect(hits, 2, reason: '$key 应出现两次（中文 + 英文），实际 $hits');
      });
    }

    test('暂停 / 继续 不能和「开始翻译」共用同一条文案', () {
      // 键不同但值可能被写成一样，那种情况下按钮切换会「看起来没反应」。
      String valueOf(String key, int nth) {
        final matches = RegExp("'$key'\\s*:\\s*'([^']*)'").allMatches(src).toList();
        return matches[nth].group(1)!;
      }

      for (var i = 0; i < 2; i++) {
        final start = valueOf('listen.start', i);
        final pause = valueOf('listen.pause', i);
        final resume = valueOf('listen.resume', i);
        expect(pause, isNot(start), reason: '第 ${i + 1} 种语言的暂停文案与开始相同');
        expect(resume, isNot(pause), reason: '第 ${i + 1} 种语言的继续文案与暂停相同');
      }
    });
  });
}
