import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/audio_route.dart';
import 'package:kunjingai_offline_translate/src/core/device_port.dart';

class _FakeDevice extends ChangeNotifier implements DevicePort {
  _FakeDevice({required this.externalAudio, this.throwOnRead = false});

  final bool externalAudio;
  final bool throwOnRead;
  int reads = 0;

  @override
  bool get connected => externalAudio;

  @override
  String? get deviceName => null;

  @override
  String? get deviceMac => null;

  @override
  int get battery => -1;

  @override
  bool get supported => true;

  @override
  bool get permission => true;

  @override
  Future<void> refresh() async {}

  @override
  Future<bool> hasExternalAudio() async {
    reads++;
    if (throwOnRead) throw StateError('端口读失败');
    return externalAudio;
  }

  @override
  Future<bool> openSettings() async => false;

  @override
  Future<bool> ensurePermission({Duration? timeout}) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('kunjingai/system');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('宿主注入 DevicePort 时以宿主的判断为准', () async {
    final yes = _FakeDevice(externalAudio: true);
    expect(await AudioRoute.hasHeadphones(device: yes), isTrue);
    expect(yes.reads, 1);

    final no = _FakeDevice(externalAudio: false);
    expect(await AudioRoute.hasHeadphones(device: no), isFalse);
  });

  test('宿主端口异常时宁可静音，不放行', () async {
    final broken = _FakeDevice(externalAudio: true, throwOnRead: true);
    expect(await AudioRoute.hasHeadphones(device: broken), isFalse);
  });

  test('SDK 空壳没注入端口时走原生 audioOut', () async {
    var called = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      called++;
      expect(call.method, 'audioOut');
      return true;
    });
    expect(await AudioRoute.hasHeadphones(), isTrue);
    expect(called, 1);
  });

  test('原生明确没接耳机：返回 false', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => false);
    expect(await AudioRoute.hasHeadphones(), isFalse);
  });

  test('原生通道不可用（测试/桌面）：默认不播', () async {
    expect(await AudioRoute.hasHeadphones(), isFalse);
  });
}
