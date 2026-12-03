import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 原生桥 `yileme/system`（hasGms / totalRamMb / rxBytes / online）的默认测试桩。
///
/// 为什么全包都需要一个默认值：测试进程里没有原生侧，**未注册的通道不会抛
/// MissingPluginException，而是永远不回包**。资源页进页面就会探「哪些语种
/// 已下载」，引擎里那个 `.timeout(2s)` 于是留下一个永不过期的 Timer，测试
/// 收尾直接挂在 `!timersPending` 上。
///
/// 默认值取「无 GMS / 在线」——与 CI 的真实情况一致：探测毫秒级返回 false，
/// 资源页保持「下载」态，golden 不受影响。
const kSystemChannel = MethodChannel('yileme/system');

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

/// 用例自己改过 `yileme/system` 之后，在 tearDown 里调它恢复默认值。
///
/// 不要用 `setMockMethodCallHandler(channel, null)` 收尾：那会把默认桩一起
/// 抹掉，同文件里后面的用例又会挂起（p0_regression_test 踩过）。
void restoreSystemChannelStub() => installSystemChannelStub();

/// 下载保活通道 `yileme/bg` 的默认桩。
///
/// 为什么也要桩：`DownloadForeground` 用 `Platform.isAndroid` 判平台，测试跑在
/// 桌面宿主上本该直接空转；但只要有用例 mock 了 `debugDefaultTargetPlatform`
/// 或跑在 Android 集成测试里，未注册的通道就会**永远不回包**，把
/// `unawaited(...)` 的 Future 永久挂住。桩成「服务起来 / 更新成功」最省心。
const kBgChannel = MethodChannel('yileme/bg');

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
