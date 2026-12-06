import 'package:flutter/foundation.dart';

/// 宿主设备状态端口。
///
/// 为什么 SDK 不自己实现蓝牙：翻译六页只需要回答两个问题 ——
/// 「现在有没有外接音频」和「能不能念出声」。真正的蓝牙读状态（profile 代理、
/// ACL 广播、BLUETOOTH_CONNECT 运行时权限）是**宿主 App 的能力**：
///   * 客户 App 可能根本没有外设，多要一条蓝牙权限纯属负担；
///   * 各 ROM 的代理行为差异极大，跟着系统打架的代码不该塞进交付件。
///
/// 所以这里只留一个抽象端口：宿主想接就 `AppState.attachDevice(port)`，
/// 不接就保持 null —— SDK 内部一律按「没有外设」处理，六页照常可用。
///
/// 注意 [hasExternalAudio] 与 [connected] 是两件事：后者只反映经典蓝牙，
/// 有线 / USB-C 耳机压根不在蓝牙体系里，用蓝牙状态代替它会让有线用户永远
/// 等不到播报。这个区分是踩出来的，别合并成一个 getter。
abstract class DevicePort implements Listenable {
  /// 当前是否有外接设备连着。
  bool get connected;

  /// 已连接设备的显示名；未连接为 null。
  String? get deviceName;

  /// 已连接设备的 MAC；未连接为 null。
  String? get deviceMac;

  /// 电量百分比，-1 = 这台设备不报电量。UI 必须据此隐藏电量条，不能显示 0%。
  int get battery;

  /// 设备本身有没有这种能力（false = 宿主不必显示任何入口）。
  bool get supported;

  /// 运行时权限是否已授权。未授权时上面的字段一律不可信。
  bool get permission;

  /// 主动核对一次真实状态（回前台 / 用户从系统设置返回时调）。
  Future<void> refresh();

  /// 当前有没有外接音频输出（有线 / USB / 蓝牙 / 助听器）。
  Future<bool> hasExternalAudio();

  /// 跳系统设置页让用户自己去连。
  Future<bool> openSettings();

  /// 确保运行时权限已拿到，返回最终结果。
  Future<bool> ensurePermission({Duration? timeout});
}
