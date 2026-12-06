import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:offline_translate/core/bt_service.dart';

/// 翻译页右上角的连接徽标必须跟着真实蓝牙状态走。
///
/// 真实故障：耳机断开后，同声听译与面对面两张页面的右上角一直显示「已连接」。
/// 表面上像两个页面没刷新，实际断点在原生：`BtBridge` 用
/// `RECEIVER_NOT_EXPORTED` 注册广播，而蓝牙广播来自 `com.android.bluetooth`
/// （uid 1002 ≠ system 1000），AMS 直接跳过投递 —— 断开事件根本进不来。
///
/// 这里守的是 Dart 这一段：只要 `BtService` 收到断开事件，两个页面必须都跟着变，
/// 不能靠重新进页面才更新。原生 flag 那段由代码审查与真机验证保证。
const _channel = MethodChannel('yileme/bt');

Future<void> _pushState(Map<String, Object?> map) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall('state', map)),
    (_) {},
  );
}

Map<String, Object?> _state({required bool connected}) => <String, Object?>{
      'supported': true,
      'enabled': true,
      'permission': true,
      'connected': connected,
      if (connected) 'name': 'Fineblue C10',
      if (connected) 'mac': 'C2:C2:ED:E2:AD:0B',
      'battery': connected ? 80 : -1,
    };

late BtService bt;

void main() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    // 初始就是「已连接」：这正是用户截图那一刻的状态。
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'status') return null;
      return _state(connected: true);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
  });

  Future<AppState> open(WidgetTester tester, String route) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 注意不能用 prepareReady()：它会把 _deviceConnected 置 true（测试辅助的
    // 「资源就绪」），于是 deviceConnected 永远为真，蓝牙断开也看不出变化。
    final state = AppState();
    // 宿主的外设端口：SDK 不带蓝牙实现，测试里自己注入一份并显式 start。
    bt = BtService();
    state.attachDevice(bt);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
    await tester.pump();
    // 纯 widget 测试不装原生通道，start 要显式调（宿主 App 装配时才自动跑）。
    await bt.start();
    await tester.pump();

    final navigator = (tester.element(find.byType(Navigator)) as StatefulElement).state;
    (navigator as NavigatorState).pushNamed(route);
    await tester.pumpAndSettle();
    return state;
  }

  for (final c in [
    (route: AppRoutes.listen, name: '同声听译'),
    (route: AppRoutes.face, name: '面对面翻译'),
  ]) {
    testWidgets('${c.name}：蓝牙断开后右上角立刻变「未连接」', (tester) async {
      await open(tester, c.route);
      expect(find.text('已连接'), findsOneWidget, reason: '进来时耳机是连着的');

      await _pushState(_state(connected: false));
      await tester.pump();
      expect(bt.connected, isFalse, reason: '事件必须先到达 service');

      expect(find.text('未连接'), findsOneWidget,
          reason: '断开事件到了就必须变，不能等重新进页面');
      expect(find.text('已连接'), findsNothing, reason: '旧状态不能残留');
    });

    testWidgets('${c.name}：重新连上也要立刻变回「已连接」', (tester) async {
      await open(tester, c.route);
      await _pushState(_state(connected: false));
      await tester.pump();
      expect(find.text('未连接'), findsOneWidget);

      await _pushState(_state(connected: true));
      await tester.pump();
      expect(find.text('已连接'), findsOneWidget);
    });
  }
}
