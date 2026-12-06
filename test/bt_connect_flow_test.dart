import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:offline_translate/core/bt_service.dart';

/// 覆盖两个真机反馈（REDMI K80 + Fineblue C10 Ae）：
/// 1. 去系统蓝牙设置连完耳机、返回首页，卡片仍停在「添加设备」；
/// 2. 耳机断开后，首页仍显示已连接。
///
/// 两条都指向同一处结构问题：Dart 侧只在冷启动查一次，之后全靠原生广播。
/// 广播在后台会被 ROM 吞掉，而且 12+ 没 BLUETOOTH_CONNECT 时原生连读都读不到。
const _channel = MethodChannel('yileme/bt');

Future<void> _pushState(Map<String, Object?> map) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall('state', map)),
    (_) {},
  );
}

Map<String, Object?> _snapshot({
  bool supported = true,
  bool enabled = true,
  bool permission = true,
  bool connected = false,
  String? name,
  String? mac,
  int battery = -1,
}) =>
    <String, Object?>{
      'supported': supported,
      'enabled': enabled,
      'permission': permission,
      'connected': connected,
      'name': name,
      'mac': mac,
      'battery': battery,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
  });

  group('ensurePermission', () {
    test('未授权时先申请，原生推回授权结果才返回 true', () async {
      var asked = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'requestPerms') {
          asked++;
          return null;
        }
        if (call.method == 'status') return _snapshot(permission: false);
        return null;
      });

      final bt = BtService();
      await bt.start();
      expect(bt.permission, isFalse);

      final pending = bt.ensurePermission(timeout: const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(asked, 1, reason: '应当真的发起了一次运行时权限请求');

      // 用户在系统弹窗里点了「允许」，原生把新状态推回来。
      await _pushState(
        _snapshot(
          permission: true,
          connected: true,
          name: 'Fineblue C10 Ae',
          mac: '0C:11:22:33:44:55',
        ),
      );

      expect(await pending, isTrue);
      expect(bt.connected, isTrue);
      expect(bt.deviceName, 'Fineblue C10 Ae');
      bt.dispose();
    });

    test('已授权时不再弹框', () async {
      var asked = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'requestPerms') asked++;
        if (call.method == 'status') return _snapshot();
        return null;
      });

      final bt = BtService();
      await bt.start();
      expect(await bt.ensurePermission(timeout: const Duration(seconds: 1)), isTrue);
      expect(asked, 0);
      bt.dispose();
    });

    test('没有蓝牙时直接返回 false，不弹一个注定无效的框', () async {
      var asked = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'requestPerms') asked++;
        if (call.method == 'status') return _snapshot(supported: false, permission: false);
        return null;
      });

      final bt = BtService();
      await bt.start();
      expect(
        await bt.ensurePermission(timeout: const Duration(milliseconds: 50)),
        isFalse,
      );
      expect(asked, 0);
      bt.dispose();
    });

    test('用户拒绝：超时后返回 false，不把调用方挂住', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'status') return _snapshot(permission: false);
        return null;
      });

      final bt = BtService();
      await bt.start();
      final sw = Stopwatch()..start();
      final ok = await bt.ensurePermission(timeout: const Duration(milliseconds: 80));
      sw.stop();
      expect(ok, isFalse);
      expect(sw.elapsedMilliseconds, lessThan(2000));
      bt.dispose();
    });
  });

  group('openBluetoothSettings', () {
    test('先要权限再跳设置页，顺序不能反', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        if (call.method == 'status') return _snapshot(permission: false);
        if (call.method == 'openSettings') return true;
        return null;
      });

      final state = AppState();
      final bt = BtService();
      state.attachDevice(bt);
      await bt.start();
      calls.clear();

      final ok = await state.openBluetoothSettings(
        permissionTimeout: const Duration(milliseconds: 50),
      );
      expect(ok, isTrue);
      expect(calls, ['requestPerms', 'openSettings']);
      state.dispose();
    });

    test('没有蓝牙时跳过权限请求，仍然能跳设置页', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        if (call.method == 'status') {
          return _snapshot(supported: false, enabled: false, permission: false);
        }
        if (call.method == 'openSettings') return true;
        return null;
      });

      final state = AppState();
      final bt = BtService();
      state.attachDevice(bt);
      await bt.start();
      calls.clear();

      await state.openBluetoothSettings();
      expect(calls, ['openSettings']);
      state.dispose();
    });
  });

  group('断开后状态要跟上', () {
    test('原生报「已无设备」时首页数据源立刻变回未连接', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'status') {
          return _snapshot(connected: true, name: 'Fineblue C10 Ae', mac: '0C:11:22:33:44:55');
        }
        return null;
      });

      final state = AppState();
      final bt = BtService();
      state.attachDevice(bt);
      await bt.start();
      expect(state.deviceConnected, isTrue);
      expect(state.deviceName, 'Fineblue C10 Ae');

      await _pushState(_snapshot(connected: false, permission: true));
      expect(state.deviceConnected, isFalse);
      expect(state.deviceName, isNull);
      expect(state.deviceBattery, -1);
      state.dispose();
    });
  });

  group('回到前台主动核对', () {
    testWidgets('从系统设置返回（resumed）会再查一次蓝牙状态', (tester) async {
      var statusCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'status') {
          statusCalls++;
          return _snapshot();
        }
        return null;
      });

      final state = AppState();
      await tester.pumpWidget(
        OfflineTranslateApp(skipConsent: true, state: state),
      );
      await tester.pump();

      final before = statusCalls;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(
        statusCalls,
        greaterThan(before),
        reason: '广播不可靠，回前台必须自己核对一次，否则连完耳机首页不更新',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('800ms 内的连续 resumed 不重复查（权限框 / 通知栏会连触发）', (tester) async {
      var statusCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'status') {
          statusCalls++;
          return _snapshot();
        }
        return null;
      });

      final state = AppState();
      await tester.pumpWidget(
        OfflineTranslateApp(skipConsent: true, state: state),
      );
      await tester.pump();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final first = statusCalls;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(statusCalls, first, reason: '节流窗口内不应再发一次');
      await tester.pumpWidget(const SizedBox());
    });
  });
}
