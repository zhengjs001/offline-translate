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
