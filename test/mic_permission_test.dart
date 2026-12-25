import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/mic_permission.dart';

/// 系统层录音权限探测：AppOps 被禁时不能把失败说成「录音或识别失败」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('kunjingai/system');

  void mockMicAllowed(Future<Object?> Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
  }

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('桌面端不查通道，直接放行', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    var called = false;
    mockMicAllowed((_) async {
      called = true;
      return false;
    });
    expect(await MicPermission.osAllowed(), isTrue);
    expect(called, isFalse);
  });

  test('安卓：系统录音权限被 AppOps 禁用时 osAllowed=false、提示「没有麦克风权限」', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockMicAllowed((call) async {
      expect(call.method, 'micAllowed');
      return false;
    });
    expect(await MicPermission.osAllowed(), isFalse);
    expect(await MicPermission.failureKey(), 'listen.micDenied');
  });

  test('安卓：权限正常时 osAllowed=true、异常仍提示通用失败', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockMicAllowed((call) async {
      expect(call.method, 'micAllowed');
      return true;
    });
    expect(await MicPermission.osAllowed(), isTrue);
    expect(await MicPermission.failureKey(), 'listen.recFailed');
  });

  test('老宿主未实现 micAllowed 时不拦，按通用失败处理', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    mockMicAllowed((_) async => throw MissingPluginException('no impl'));
    expect(await MicPermission.osAllowed(), isTrue);
    expect(await MicPermission.failureKey(), 'listen.recFailed');
  });

  test('iOS 同样走 micAllowed，被拒时提示权限', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    mockMicAllowed((call) async {
      expect(call.method, 'micAllowed');
      return false;
    });
    expect(await MicPermission.osAllowed(), isFalse);
    expect(await MicPermission.failureKey(), 'listen.micDenied');
  });
}
