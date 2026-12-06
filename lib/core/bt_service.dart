import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:kunjingai_offline_translate/host.dart';

/// 蓝牙外设状态（W10）。
///
/// 数据全部来自系统：连接态与设备名走 `BluetoothProfile` 代理和 ACL 广播，
/// 电量走 `ACTION_BATTERY_LEVEL_CHANGED`。App 不扫描、不配对、不主动重连
/// （A2DP / HEADSET 的 connect 是 @hide，公共 API 调不到）。
@immutable
class BtSnapshot {
  const BtSnapshot({
    this.supported = false,
    this.enabled = false,
    this.permission = false,
    this.connected = false,
    this.name,
    this.mac,
    this.battery = -1,
  });

  /// 设备本身有没有蓝牙（false = 不必显示任何蓝牙入口）。
  final bool supported;

  /// 系统蓝牙开关。
  final bool enabled;

  /// 12+ 的 BLUETOOTH_CONNECT 是否已授权。没授权时其余字段一律不可信。
  final bool permission;

  /// 当前是否有外设连着。
  final bool connected;

  /// 已连接设备的显示名；未连接时退化为手机自身的蓝牙名。
  final String? name;

  final String? mac;

  /// 0~100，-1 表示这台设备不报电量（不是 0%）。
  final int battery;

  bool get hasBattery => battery >= 0;

  static const empty = BtSnapshot();

  BtSnapshot merge(Object? raw) {
    if (raw is! Map) return this;
    int i(String k, int d) => (raw[k] as num?)?.toInt() ?? d;
    return BtSnapshot(
      supported: raw['supported'] as bool? ?? supported,
      enabled: raw['enabled'] as bool? ?? enabled,
      permission: raw['permission'] as bool? ?? permission,
      connected: raw['connected'] as bool? ?? connected,
      name: raw['name'] as String?,
      mac: raw['mac'] as String?,
      battery: i('battery', -1),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is BtSnapshot &&
      other.supported == supported &&
      other.enabled == enabled &&
      other.permission == permission &&
      other.connected == connected &&
      other.name == name &&
      other.mac == mac &&
      other.battery == battery;

  @override
  int get hashCode =>
      Object.hash(supported, enabled, permission, connected, name, mac, battery);

  @override
  String toString() =>
      'BtSnapshot(supported: $supported, enabled: $enabled, '
      'permission: $permission, connected: $connected, name: $name, '
      'mac: $mac, battery: $battery)';
}

/// 蓝牙状态的 Dart 侧门面。
///
/// 原生侧（[BtBridge]）把广播折成一条 `state` 事件推过来，这里只做两件事：
/// 缓存最新快照 + 通知监听者。首页卡片、设备门控都读它。
class BtService extends ChangeNotifier implements DevicePort {
  BtService({MethodChannel? channel})
      : _ch = channel ?? const MethodChannel('yileme/bt');

  final MethodChannel _ch;

  BtSnapshot _snapshot = BtSnapshot.empty;
  BtSnapshot get snapshot => _snapshot;

  bool _started = false;
  bool _disposed = false;

  @override
  bool get connected => _snapshot.connected;
  bool get enabled => _snapshot.enabled;
  @override
  bool get supported => _snapshot.supported;
  @override
  bool get permission => _snapshot.permission;

  /// 已连接设备名；未连接时为 null（首页据此决定显示哪套卡片）。
  @override
  String? get deviceName => _snapshot.connected ? _snapshot.name : null;

  @override
  String? get deviceMac => _snapshot.connected ? _snapshot.mac : null;

  /// 电量百分比，-1 = 这台设备不报电量。UI 必须据此隐藏电量条，不能显示 0%。
  @override
  int get battery => _snapshot.connected ? _snapshot.battery : -1;

  /// 注册事件监听并主动查一次状态。桌面 / 测试环境没有原生实现，
  /// `invokeMethod` 会抛 MissingPluginException —— 静默当作「不支持蓝牙」。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _ch.setMethodCallHandler(_onNativeCall);
    await refresh();
  }

  @override
  Future<void> refresh() async {
    try {
      final map = await _ch.invokeMethod<Map<Object?, Object?>>('status');
      _applyRaw(map);
    } on MissingPluginException {
      _applyRaw(const BtSnapshot());
    } on PlatformException {
      _applyRaw(const BtSnapshot());
    }
  }

  /// 当前有没有外接音频输出（有线耳机 / USB 耳机 / 蓝牙耳机 / 助听器）。
  ///
  /// 和 [connected] 是两件事：那个只反映**经典蓝牙**，有线、USB-C 耳机压根不在
  /// 蓝牙体系里。用蓝牙状态代替这个判断，有线耳机用户就会被当成外放，永远等不到
  /// 播报，所以要问系统当前输出路由。
  ///
  /// 现在**只有听译页**用它：那边麦克风常开、边录边播，外放会被同一台手机的
  /// 麦克风录进下一句，所以没耳机时宁可不念。面对面页已经不需要这个前置条件了
  /// —— 那边是收麦之后才播，麦克风已关（见 `FacePage._autoSpeak`）。
  ///
  /// 每次现查（原生侧只读一遍当前路由，几十微秒），不做缓存：插拔耳机要立刻
  /// 生效，缓存反而会滞后。
  @override
  Future<bool> hasExternalAudio() async {
    if (_disposed) return false;
    try {
      return await _ch.invokeMethod<bool>('audioOut') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 跳系统蓝牙设置。App 内不再维护自己的蓝牙页 —— 配对、重连、改名字本来
  /// 都是系统的事，抄一份只会跟着各 ROM 打架。
  @override
  Future<bool> openSettings() async {
    try {
      return await _ch.invokeMethod<bool>('openSettings') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 12+ 申请 BLUETOOTH_CONNECT。原生侧发完请求会推一条 state 回来。
  Future<void> requestPermission() async {
    try {
      await _ch.invokeMethod('requestPerms');
    } on PlatformException {
      // 用户拒绝 / 系统不给弹窗：保持未授权态，UI 会继续显示引导。
    } on MissingPluginException {
      // 桌面环境没有蓝牙通道，忽略。
    }
  }

  /// 确保 12+ 的 BLUETOOTH_CONNECT 已授权，返回最终是否拿到。
  ///
  /// 为什么必须显式要：系统**不会**因为「读一眼蓝牙状态」自动弹窗。没授权时
  /// 原生侧 [statusNow] 里除 supported 全是 false，`getProfileProxy` 也直接
  /// 被 [canConnect] 拦掉 —— 对外表现就是「耳机明明连着，首页一直显示添加
  /// 设备」。所以跳系统设置页之前先要权限，否则用户连完回来我们仍然读不到。
  ///
  /// 没有蓝牙 / 桌面环境直接返回 false，不弹一个注定无效的框。
  @override
  Future<bool> ensurePermission({Duration? timeout}) async {
    if (_disposed) return false;
    if (_snapshot.permission) return true;
    if (!_snapshot.supported) return false;
    final done = Completer<bool>();
    void onChange() {
      if (!done.isCompleted && _snapshot.permission) done.complete(true);
    }

    addListener(onChange);
    try {
      await requestPermission();
      // 用户可能过几秒才点「允许」，也可能直接把框划掉：超时按当时的真实状态算，
      // 不在这里猜。
      return await done.future.timeout(
        timeout ?? const Duration(seconds: 8),
        onTimeout: () => _snapshot.permission,
      );
    } finally {
      removeListener(onChange);
      if (!done.isCompleted) done.complete(false);
    }
  }

  Future<Object?> _onNativeCall(MethodCall call) async {
    if (call.method == 'state') _applyRaw(call.arguments);
    return null;
  }

  void _applyRaw(Object? raw) {
    if (_disposed) return;
    final next = _snapshot.merge(raw);
    if (next == _snapshot) return;
    _snapshot = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _ch.setMethodCallHandler(null);
    super.dispose();
  }
}
