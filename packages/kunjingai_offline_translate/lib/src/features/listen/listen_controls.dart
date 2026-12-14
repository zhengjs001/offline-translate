import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 录音按钮在某个状态下应该长什么样。
///
/// 抽成纯函数是为了能单测：听译页依赖麦克风、ASR、TTS 三个插件，测试环境
/// 搭不起整页，而「按下去之后变成什么」恰恰是最容易写反的地方 —— 录音中
/// 应该显示暂停图标（暗示「点我暂停」），不是话筒。
@immutable
class ListenControl {
  /// proto_icon 的图标名。
  final String icon;

  /// 按钮下方主文案的键。
  final String labelKey;

  /// 是否显示计时行。
  final bool showTimer;

  /// 计时是否在走。暂停时停住，表盘才是「本次真正收音的时长」。
  final bool timerRunning;

  const ListenControl({
    required this.icon,
    required this.labelKey,
    this.showTimer = false,
    this.timerRunning = false,
  });

  @override
  bool operator ==(Object other) =>
      other is ListenControl &&
      other.icon == icon &&
      other.labelKey == labelKey &&
      other.showTimer == showTimer &&
      other.timerRunning == timerRunning;

  @override
  int get hashCode => Object.hash(icon, labelKey, showTimer, timerRunning);

  @override
  String toString() =>
      'ListenControl(icon: $icon, labelKey: $labelKey, showTimer: $showTimer, timerRunning: $timerRunning)';

  // ── 模型加载中按钮外圈的扫描环 ──────────────────────────────────────────
  //
  // 环画在 64 按钮**外面**：外径 76，等于左右各让出 6px。上面有 36px 空档
  // （timerSlot 22 + timerGap 14）、下面有 10px（labelGap），都不改布局常量，
  // 按钮坐标才能和三个录音状态完全重合。

  /// 环的外径。按钮 64 + 两侧各 6。
  static const double ringDiameter = 76;

  /// 环宽。2.5 在 3x 屏上是 7.5 物理像素，看得清又不糊。
  static const double ringStroke = 2.5;

  /// 亮弧占整圈的比例。
  ///
  /// 21% → 32%（12-14 真机反馈）：Legend 上 21% 的短弧配 1.35s 周期，
  /// 肉眼判断成「不转」；K80 上就看得见。同样代码两台机器两种主观感受，
  /// 说明问题在弧长不够醒目，而不是动画没跑。32% 一眼能看出在转。
  static const double ringArcFraction = 0.32;

  /// 转一圈的时间。
  ///
  /// 1350ms → 1100ms：配合加长的弧，1.1s 一圈既明显不焦虑，也压得住
  /// 「是不是卡住了」的疑虑。上限仍是注释里说的 2s（再慢就像死了）。
  static const Duration ringPeriod = Duration(milliseconds: 1100);

  /// 环的描边半径（到笔划中心）。外径减半个环宽。
  static const double ringRadius = ringDiameter / 2 - ringStroke / 2;

  /// 进度 `t`（0..1，超范围自动取小数部分）时亮弧的旋转角（弧度，从 12 点起）。
  static double ringAngle(double t) => (t % 1.0) * 2 * math.pi;

  /// 话筒不透明度：一个周期内 1.0 → 0.5 → 1.0，和转一圈同步。
  ///
  /// 同步而不是各转各的：随机相位的呼吸看着像两段互不相干的动画，
  /// 同相位才像一个整体在「转」。
  static double pulseOpacity(double t) =>
      0.75 + 0.25 * math.cos(2 * math.pi * (t % 1.0));
}

/// 状态 → 按钮形态。
///
/// [idleLabelKey] 由调用方给：待机时的文案还背着「ASR 加载中 / 资源包缺失 /
/// 开始翻译」这层判断，不属于按钮状态机本身。
///
/// 只有三种状态。会话结束不走按钮 —— 它是点左上角返回时弹的保存确认。
ListenControl listenControl(String state, {required String idleLabelKey}) {
  switch (state) {
    case 'recording':
      return const ListenControl(
        icon: 'pause',
        labelKey: 'listen.pause',
        showTimer: true,
        timerRunning: true,
      );
    case 'paused':
      return const ListenControl(
        icon: 'play',
        labelKey: 'listen.resume',
        showTimer: true,
        timerRunning: false,
      );
    default:
      return ListenControl(icon: 'mic', labelKey: idleLabelKey);
  }
}
