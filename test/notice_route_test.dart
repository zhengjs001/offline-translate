import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/download_foreground.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

import 'support/system_channel_stub.dart';

/// 「点通知回资源页」这条链路的端到端用例。
///
/// 链路：原生（安卓 intent extra / iOS `UNNotificationResponse`）
///   → `kunjingai/bg` 的 `openRoute` 反调
///   → `DownloadForeground.onOpenRoute`
///   → App 的 `_openRouteFromNotice`
///   → `AppNav.go` → 资源页
///
/// 这里只测「Dart 侧收到 openRoute 之后」这一段：原生侧发什么字符串由两端各自
/// 决定，而**两端的字符串并不一样**（安卓裸名 `resources`，iOS `"/s-resources"`），
/// 所以两种都喂一遍。
void main() {
  setUp(() {
    NetworkProbe.overrideForTest = () async => true;
    // 桌面宿主上 `Platform.isAndroid/isIOS` 都是 false，不打开这个开关
    // `installRouteChannel` 会直接 return，通道监听根本不会装。
    DownloadForeground.debugForceSupported = true;
    installSystemChannelStub();
    installBgChannelStub();
  });

  tearDown(() {
    NetworkProbe.overrideForTest = null;
    DownloadForeground.debugReset();
    restoreSystemChannelStub();
    installBgChannelStub();
  });

  Future<void> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      OfflineTranslateApp(skipConsent: true, state: AppState()..prepareReady()),
    );
    await tester.pump();
  }

  /// 模拟原生侧反调 `openRoute`。
  ///
  /// 用 `channelBuffers.push` 而不是 `handlePlatformMessage`：后者已废弃，
  /// 且它请求的是「我主动调平台」，方向正好相反。
  Future<void> fireOpenRoute(WidgetTester tester, String route) async {
    ServicesBinding.instance.channelBuffers.push(
      'kunjingai/bg',
      const StandardMethodCodec()
          .encodeMethodCall(MethodCall('openRoute', {'route': route})),
      (ByteData? _) {},
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('安卓发的裸名 resources 也能落到资源页（不是兜底回首页）', (tester) async {
    await pumpApp(tester);
    expect(find.byType(ResourcesPage), findsNothing);

    await fireOpenRoute(tester, 'resources');

    expect(find.byType(ResourcesPage), findsOneWidget,
        reason: '宿主 onGenerateRoute 查不到裸名会兜底回首页，这条链路必须自己映射');
  });

  testWidgets('iOS 发的 SDK 常量 /s-resources 直接认得', (tester) async {
    await pumpApp(tester);

    await fireOpenRoute(tester, '/s-resources');

    expect(find.byType(ResourcesPage), findsOneWidget);
  });
}
