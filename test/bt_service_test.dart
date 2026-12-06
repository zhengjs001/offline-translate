import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:offline_translate/core/bt_service.dart';

const _channel = MethodChannel('yileme/bt');

/// 模拟原生侧推一条 state 事件（相当于 BtBridge 里的 invokeMethod("state")）。
Future<void> _pushState(Map<String, Object?> map) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall('state', map)),
    (_) {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
  });

  test('status 拉到已连接设备时快照齐全', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'status') return null;
      return <String, Object?>{
        'supported': true,
        'enabled': true,
        'permission': true,
        'connected': true,
        'name': 'i96',
        'mac': 'A4:CF:12:34:56:78',
        'battery': 85,
      };
    });

    final bt = BtService();
    await bt.start();
    expect(bt.supported, isTrue);
    expect(bt.enabled, isTrue);
    expect(bt.connected, isTrue);
    expect(bt.deviceName, 'i96');
    expect(bt.deviceMac, 'A4:CF:12:34:56:78');
    expect(bt.battery, 85);
    bt.dispose();
  });

  test('电量 -1 表示这台设备不报电量，UI 要能区分 0% 与未知', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'status') return null;
      return <String, Object?>{
        'supported': true,
        'enabled': true,
        'permission': true,
        'connected': true,
        'name': 'SG10',
        'mac': '11:22:33:44:55:66',
        'battery': -1,
      };
    });

    final bt = BtService();
    await bt.start();
    expect(bt.battery, -1);
    expect(bt.snapshot.hasBattery, isFalse);
    bt.dispose();
  });

  test('未连接时不把手机自身的蓝牙名当成设备名', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'status') return null;
      return <String, Object?>{
        'supported': true,
        'enabled': true,
        'permission': true,
        'connected': false,
        'name': '米米的 K80',
        'mac': 'AA:BB:CC:DD:EE:FF',
        'battery': 85,
      };
    });

    final bt = BtService();
    await bt.start();
    expect(bt.connected, isFalse);
    expect(bt.deviceName, isNull, reason: '未连接时首页应该走「添加设备」那套卡');
    expect(bt.deviceMac, isNull);
    expect(bt.battery, -1, reason: '未连接不该显示任何电量');
    bt.dispose();
  });

  test('原生推 state 事件会更新快照并通知监听者', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'status') return null;
      return <String, Object?>{
        'supported': true,
        'enabled': false,
        'permission': true,
        'connected': false,
      };
    });

    final bt = BtService();
    await bt.start();
    var notified = 0;
    bt.addListener(() => notified++);

    await _pushState(<String, Object?>{
      'supported': true,
      'enabled': true,
      'permission': true,
      'connected': true,
      'name': 'L10 Air',
      'mac': 'AA:11:BB:22:CC:33',
      'battery': 40,
    });

    expect(notified, 1);
    expect(bt.connected, isTrue);
    expect(bt.deviceName, 'L10 Air');
    expect(bt.battery, 40);

    // 同一条事件重复推不该再通知（避免无意义的整页重绘）
    await _pushState(<String, Object?>{
      'supported': true,
      'enabled': true,
      'permission': true,
      'connected': true,
      'name': 'L10 Air',
      'mac': 'AA:11:BB:22:CC:33',
      'battery': 40,
    });
    expect(notified, 1);
    bt.dispose();
  });

  test('没有原生实现（桌面 / 测试宿主）时降级为「不支持蓝牙」而不是抛异常', () async {
    final bt = BtService();
    await bt.start();
    expect(bt.supported, isFalse);
    expect(bt.connected, isFalse);
    expect(await bt.openSettings(), isFalse);
    bt.dispose();
  });

  group('AppState 接入', () {
    test('deviceConnected 跟随真实蓝牙状态', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method != 'status') return null;
        return <String, Object?>{
          'supported': true,
          'enabled': true,
          'permission': true,
          'connected': true,
          'name': 'i96',
          'mac': 'A4:CF:12:34:56:78',
          'battery': 62,
        };
      });

      final state = AppState();
      expect(state.deviceConnected, isFalse);
      final bt = BtService();
      state.attachDevice(bt);
      await bt.start();
      expect(state.deviceConnected, isTrue);
      expect(state.deviceName, 'i96');
      expect(state.deviceBattery, 62);
      state.dispose();
    });

    test('蓝牙断开后门控重新生效', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method != 'status') return null;
        return <String, Object?>{
          'supported': true,
          'enabled': true,
          'permission': true,
          'connected': true,
          'name': 'i96',
          'mac': 'A4:CF:12:34:56:78',
          'battery': 62,
        };
      });

      final state = AppState();
      final bt = BtService();
      state.attachDevice(bt);
      await bt.start();
      expect(state.deviceConnected, isTrue);

      await _pushState(<String, Object?>{
        'supported': true,
        'enabled': true,
        'permission': true,
        'connected': false,
      });
      expect(state.deviceConnected, isFalse);
      state.dispose();
    });

    test('测试辅助 connectDevice 仍能绕过门控（门控类单测依赖它）', () {
      final state = AppState();
      state.connectDevice();
      expect(state.deviceConnected, isTrue);
      state.dispose();
    });
  });
}
