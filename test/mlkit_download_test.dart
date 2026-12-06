import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/mlkit_engine.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// ML Kit 语种模型下载的回归。
///
/// 真机结论（PCHM00 / 国内网络 / 无代理）：
///   1. 插件的 `downloadModel` Future 会长时间不返回，但模型其实在后台下好了；
///   2. 域名可达性不能当判据：`gvt1-cn.com` 主域 443 通，真实的
///      `rr4---sn-*.gvt1-cn.com` 节点却超时；
///   3. 国内直连的失败形态是「一点数据都收不到」，界面却要干等 180s。
/// 所以引擎改成「触发 + 轮询落盘」，再用流量采样把「根本下不动」快速判掉。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mlkitChannel = MethodChannel('google_mlkit_on_device_translator');
  const systemChannel = MethodChannel('kunjingai/system');

  /// [rx] 每次采样设备累计接收字节；传 null 表示通道拿不到值（放弃流量判据）。
  /// [free] 可用空间字节；传 null 表示量不到（跳过存储预检）。
  /// [mlkitThrows] 模拟「有 GMS 但 ModelManager 不应答」。
  void mockChannels({
    required bool downloaded,
    int Function()? rx,
    int? free,
    bool mlkitThrows = false,
  }) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(systemChannel, (call) async {
      switch (call.method) {
        case 'hasGms':
          return true;
        case 'rxBytes':
          return rx?.call();
        case 'freeBytes':
          return free;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(mlkitChannel, (call) async {
      if (mlkitThrows) {
        throw PlatformException(code: 'error', message: 'model manager dead');
      }
      if (call.method == 'nlp#manageLanguageModelModels') {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (args['task'] == 'check') return downloaded;
        return true; // download 假装成功，但文件始终没落盘
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(systemChannel, null);
      messenger.setMockMethodCallHandler(mlkitChannel, null);
    });
  }

  test('downloadModel：模型迟迟未落盘时按 downloadTimeout 收敛为 timeout', () async {
    // 不设上限的话，真机上按钮会一直停在「正在下载」，用户以为卡死。
    MockStatics.reset();
    var rx = 0;
    mockChannels(downloaded: false, rx: () => rx += 4 * 1024 * 1024);
    MlkitTranslatorEngine.downloadTimeout = const Duration(milliseconds: 150);
    // 窗口放大，确保走的是超时分支而不是流量分支。
    MlkitTranslatorEngine.trafficProbeWindow = const Duration(seconds: 30);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final sw = Stopwatch()..start();
    final outcome = await engine.downloadModel('ja');
    sw.stop();

    expect(outcome, ModelDownloadOutcome.timeout, reason: '文件没落盘就不能报成功');
    expect(sw.elapsedMilliseconds, lessThan(3000),
        reason: '必须受 downloadTimeout 约束，不能无限轮询');
  });

  test('downloadModel：模型已落盘时返回 success', () async {
    MockStatics.reset();
    mockChannels(downloaded: true);
    MlkitTranslatorEngine.downloadTimeout = const Duration(seconds: 2);
    // 采样间隔必须小于超时，否则第一觉睡醒就已经越界、查不到落盘。
    // 真机上 2s 间隔配 10min 上限不存在这个问题，测试把两者都压短了。
    MlkitTranslatorEngine.sampleInterval = const Duration(milliseconds: 300);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final sw = Stopwatch()..start();
    final outcome = await engine.downloadModel('zh');
    sw.stop();

    expect(outcome, ModelDownloadOutcome.success);
    expect(sw.elapsedMilliseconds, lessThan(1500), reason: '不该白等到超时');
  });

  test('downloadModel：窗口内设备毫无流量 → 立刻判 noTraffic，不耗满超时', () async {
    // 这是国内直连的真实形态：TCP 连不上 CDN 节点，插件不报错也不返回。
    // 必须快速收敛，否则用户盯着「正在下载」干等三分钟，最后还没有任何提示。
    MockStatics.reset();
    mockChannels(downloaded: false, rx: () => 1000); // 始终不变
    MlkitTranslatorEngine.downloadTimeout = const Duration(seconds: 5);
    MlkitTranslatorEngine.trafficProbeWindow = const Duration(milliseconds: 120);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final sw = Stopwatch()..start();
    final outcome = await engine.downloadModel('cy');
    sw.stop();

    expect(outcome, ModelDownloadOutcome.noTraffic);
    expect(sw.elapsedMilliseconds, lessThan(2000),
        reason: '流量判据命中就该立刻返回，不该等 downloadTimeout');
  });

  test('downloadModel：总时长已过但模型已落盘时返回 success 而不是 timeout', () async {
    // 真机上的经典错判：用户把 App 切后台几分钟，回来时早已越过总上限，
    // 旧实现循环开头先判超时直接 break，把「其实在后台下好了」报成失败；
    // 用户点一下重试又立刻变成「已下载」，前后矛盾。
    // 新实现先查落盘再判超时。
    MockStatics.reset();
    mockChannels(downloaded: true);
    MlkitTranslatorEngine.downloadTimeout = Duration.zero;
    addTearDown(MockStatics.reset);

    final outcome = await MlkitTranslatorEngine().downloadModel('zh');

    expect(outcome, ModelDownloadOutcome.success);
  });

  test('downloadModel：force 跳过流量判据，仍按超时收敛', () async {
    // 用户看到「网络可能不通」后坚持再试：这次不许被采样拦住。
    MockStatics.reset();
    mockChannels(downloaded: false, rx: () => 1000);
    MlkitTranslatorEngine.downloadTimeout = const Duration(milliseconds: 150);
    MlkitTranslatorEngine.trafficProbeWindow = const Duration(milliseconds: 50);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final outcome = await engine.downloadModel('cy', force: true);

    expect(outcome, ModelDownloadOutcome.timeout,
        reason: 'force 时不应返回 noTraffic');
  });

  test('downloadModel：中途断流 → stalled，不拖到总超时', () async {
    // 这是新增判据。原实现只判「一次总流量」和「总超时」，中间那段
    // 「下了一半然后停住」完全没覆盖：用户看着进度条不动，得等满十分钟。
    MockStatics.reset();
    var rx = 0;
    var calls = 0;
    mockChannels(downloaded: false, rx: () {
      calls++;
      // 前几轮猛涨（建立流动），之后彻底停住。
      if (calls <= 3) rx += 5 * 1024 * 1024;
      return rx;
    });
    MlkitTranslatorEngine.downloadTimeout = const Duration(seconds: 8);
    MlkitTranslatorEngine.trafficProbeWindow = const Duration(milliseconds: 100);
    MlkitTranslatorEngine.stallWindow = const Duration(milliseconds: 300);
    MlkitTranslatorEngine.stallThreshold = 10 * 1024;
    MlkitTranslatorEngine.sampleInterval = const Duration(milliseconds: 50);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final sw = Stopwatch()..start();
    final outcome = await engine.downloadModel('ko');
    sw.stop();

    expect(outcome, ModelDownloadOutcome.stalled);
    expect(sw.elapsedMilliseconds, lessThan(3000),
        reason: '断流要在卡死窗口内收敛，不能等满 downloadTimeout');
  });

  test('downloadModel：空间不足 → noSpace，一次下载都不触发', () async {
    MockStatics.reset();
    mockChannels(downloaded: false, free: 10 * 1024 * 1024);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final outcome = await engine.downloadModel('de');

    expect(outcome, ModelDownloadOutcome.noSpace,
        reason: '空间不够时不该让用户白等十分钟');
  });

  test('downloadModel：GMS 装但不应答 → noGmsHealthy（不是 unsupported）', () async {
    // 两者现象相同（都下不了），处置不同：这个还能让用户去更新 Play 服务，
    // 混成一句「设备不支持」等于劝退一个本来能救的设备。
    MockStatics.reset();
    mockChannels(downloaded: false, mlkitThrows: true);
    addTearDown(MockStatics.reset);

    final engine = MlkitTranslatorEngine();
    final outcome = await engine.downloadModel('fr');

    expect(outcome, ModelDownloadOutcome.noGmsHealthy);
    expect(engine.blockReason, EngineUnavailableReason.gmsUnresponsive);
  });
}

/// 恢复静态超时/阈值，避免用例之间互相污染。
class MockStatics {
  static void reset() {
    MlkitTranslatorEngine.downloadTimeout = const Duration(minutes: 10);
    MlkitTranslatorEngine.trafficProbeWindow = const Duration(seconds: 12);
    MlkitTranslatorEngine.trafficProbeThreshold = 60 * 1024;
    MlkitTranslatorEngine.stallWindow = const Duration(seconds: 30);
    MlkitTranslatorEngine.stallThreshold = 10 * 1024;
    MlkitTranslatorEngine.sampleInterval = const Duration(seconds: 2);
    MlkitTranslatorEngine.minFreeBytes = 200 * 1024 * 1024;
  }
}
