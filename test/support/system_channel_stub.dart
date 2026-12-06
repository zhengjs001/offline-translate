import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 原生桥 `kunjingai/system`（hasGms / totalRamMb / rxBytes / online）的默认测试桩。
///
/// 为什么全包都需要一个默认值：测试进程里没有原生侧，**未注册的通道不会抛
/// MissingPluginException，而是永远不回包**。资源页进页面就会探「哪些语种
/// 已下载」，引擎里那个 `.timeout(2s)` 于是留下一个永不过期的 Timer，测试
/// 收尾直接挂在 `!timersPending` 上。
///
/// 默认值取「无 GMS / 在线」——与 CI 的真实情况一致：探测毫秒级返回 false，
/// 资源页保持「下载」态，golden 不受影响。
const kSystemChannel = MethodChannel('kunjingai/system');

void installSystemChannelStub({bool hasGms = false, bool online = true}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    kSystemChannel,
    (call) async => switch (call.method) {
      'hasGms' => hasGms,
      'online' => online,
      // 下载前会查一次可用空间。返回 null 也算「量不到」，引擎会跳过预检，
      // 但显式给一个大值更接近真机：默认桩不该悄悄改变被测路径。
      'freeBytes' => 1 << 30,
      // 流量判据的基线。给 0 是安全值：下载循环里若真走到采样，增量恒为 0，
      // 12s 后按 noTraffic 收敛（测试注入的假引擎一般自己返结果，用不到）。
      'rxBytes' => 0,
      'totalRamMb' => 8000,
      _ => null,
    },
  );
}

/// 用例自己改过 `kunjingai/system` 之后，在 tearDown 里调它恢复默认值。
///
/// 不要用 `setMockMethodCallHandler(channel, null)` 收尾：那会把默认桩一起
/// 抹掉，同文件里后面的用例又会挂起（p0_regression_test 踩过）。
void restoreSystemChannelStub() => installSystemChannelStub();

/// 下载保活通道 `kunjingai/bg` 的默认桩。
///
/// 为什么也要桩：`DownloadForeground` 用 `Platform.isAndroid` 判平台，测试跑在
/// 桌面宿主上本该直接空转；但只要有用例 mock 了 `debugDefaultTargetPlatform`
/// 或跑在 Android 集成测试里，未注册的通道就会**永远不回包**，把
/// `unawaited(...)` 的 Future 永久挂住。桩成「服务起来 / 更新成功」最省心。
const kBgChannel = MethodChannel('kunjingai/bg');

void installBgChannelStub() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    kBgChannel,
    (call) async => switch (call.method) {
      'start' => true,
      _ => null,
    },
  );
}

/// `path_provider` 的默认桩。
///
/// 同一个坑：测试进程里没有原生侧，`getApplicationSupportDirectory()`
/// **永远不回包**。谁踩了？ASR 预热第一步就是解析模型目录
/// （`AsrService.resolveModelDir`），于是 `loading` 永远为 true：
///
/// - 听译页底部永远显示「语音模型加载中…」，看起来像卡死；
/// - 加载环是无限循环动画，`pumpAndSettle` 一律超时
///   （adapt / golden / conn_badge / p0_regression / same_lang 全挂）；
/// - 真实状态其实是「模型没下载」，页面本该显示「缺失」而不是「加载中」。
///
/// 返回一个每进程一个的临时目录：与真机语义一致（目录存在、可写），
/// 让 767MB 的模型目录检查老老实实返回「不存在」，预热几毫秒就收敛。
const kPathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

void installPathProviderStub() {
  final dir = Directory.systemTemp.createTempSync('yileme_test_');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    kPathProviderChannel,
    (call) async => switch (call.method) {
      // 新接口是 ...Directory，老接口是 ...Path，两套都认：
      // 换 path_provider 版本时不会突然全挂在这个桩上。
      'getTemporaryDirectory' ||
      'getApplicationSupportDirectory' ||
      'getApplicationDocumentsDirectory' ||
      'getApplicationCacheDirectory' ||
      'getLibraryDirectory' ||
      'getStorageDirectory' ||
      'getTemporaryPath' ||
      'getApplicationSupportPath' ||
      'getApplicationDocumentsPath' ||
      'getApplicationCachePath' ||
      'getLibraryPath' =>
        dir.path,
      'getExternalStorageDirectories' || 'getExternalStoragePaths' => <String>[dir.path],
      'getExternalCacheDirectories' => <String>[dir.path],
      'getDownloadsDirectory' || 'getDownloadsPath' => dir.path,
      _ => null,
    },
  );
}
