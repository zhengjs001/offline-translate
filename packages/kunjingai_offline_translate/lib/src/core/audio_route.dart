import 'package:flutter/services.dart';

import 'device_port.dart';

/// 自动播报前的「耳机门控」。
///
/// 同传听译与面对面都是自动念译文：没有耳机时外放会被同一台手机的麦克风
/// 录进下一句，听译还会自我复读。所以默认策略改为**没确认接耳机就不自动播**
/// （只上屏，用户仍可手动点喇叭）。
///
/// 判定顺序：
///   1. 宿主注入过 [DevicePort] → 用它的 [DevicePort.hasExternalAudio]（宿主
///      最清楚自己的蓝牙外设 / 系统音频路由）；
///   2. 没注入（如 SDK 空壳 demo）→ 走 SDK 自带原生 `kunjingai/system.audioOut`
///      （安卓 `AudioManager` 输出设备 / iOS `AVAudioSession` 路由），有线、
///      USB、蓝牙耳机都算；
///   3. 原生不可用（桌面 / 测试 / 通道异常）→ `false`，宁可不念也不外放。
class AudioRoute {
  const AudioRoute._();

  static const MethodChannel _channel = MethodChannel('kunjingai/system');

  static Future<bool> hasHeadphones({DevicePort? device}) async {
    if (device != null) {
      try {
        return await device.hasExternalAudio();
      } catch (_) {
        return false;
      }
    }
    try {
      return await _channel.invokeMethod<bool>('audioOut') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
