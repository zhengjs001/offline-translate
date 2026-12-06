import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/lang_download_hub.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// 可控的假引擎：按语种给出预设结果，并记录调用顺序与并发度。
class _FakeEngine implements TranslatorEngine {
  _FakeEngine({
    this.available = true,
    this.downloaded = const <String>{},
    this.failures = const <String, ModelDownloadOutcome>{},
    this.delay = Duration.zero,
  });

  bool available;
  Set<String> downloaded;
  Map<String, ModelDownloadOutcome> failures;
  Duration delay;

  final List<String> downloads = [];
  int _concurrent = 0;
  int maxConcurrent = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> isModelDownloaded(String targetLang) async =>
      downloaded.contains(targetLang);

  @override
  Future<ModelDownloadOutcome> downloadModel(
    String targetLang, {
    bool force = false,
  }) async {
    downloads.add(targetLang);
    _concurrent++;
    if (_concurrent > maxConcurrent) maxConcurrent = _concurrent;
    try {
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      final outcome = failures[targetLang] ?? ModelDownloadOutcome.success;
      if (outcome == ModelDownloadOutcome.success) {
        downloaded = {...downloaded, targetLang};
      }
      return outcome;
    } finally {
      _concurrent--;
    }
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async =>
      TranslateResult.ok(text);

  @override
  Future<void> dispose() async {}
}

void main() {
  setUp(() {
    // hub 的流量估算会读整机接收字节。测试里通道未注册、`rxBytes` 会永不
    // 回包，注入假探测让 isTestOverride 为真，从而跳过那段 timer。
    NetworkProbe.overrideForTest = () async => true;
  });

  tearDown(() => NetworkProbe.overrideForTest = null);

  LangDownloadHub makeHub(_FakeEngine engine, {bool Function()? core}) {
    final hub = LangDownloadHub(
      engine: engine,
      coreDownloading: core ?? () => false,
      // 缩到毫秒级：重试队列的默认 30s/120s/300s 会把测试挂死。
      retryDelays: const [Duration(milliseconds: 20)],
    );
    addTearDown(hub.dispose);
    return hub;
  }

  test('startAll：串行跑完，任何时刻只有一个在下载', () async {
    final engine = _FakeEngine(delay: const Duration(milliseconds: 5));
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja', 'ko']);

    await hub.startAll(const ['en', 'ja', 'ko']);

    expect(engine.downloads, ['en', 'ja', 'ko'], reason: '按入队顺序执行');
    expect(engine.maxConcurrent, 1, reason: '必须串行，两个并发会让流量估算串号');
    expect(hub.stateOf('en'), LangDlState.done);
    expect(hub.batchDone, 3);
    expect(hub.batchRunning, isFalse);
  });

  test('队列不依赖页面：订阅方为 null 时照样全部跑完', () async {
    // 这是本次改造的核心诉求 —— 用户点了返回，页面（订阅方）没了，
    // 剩下排队的语种必须继续下完。
    final engine = _FakeEngine();
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja']);
    hub.onChanged = null; // 页面已销毁

    await hub.startAll(const ['en', 'ja']);

    expect(engine.downloads, ['en', 'ja']);
    expect(hub.stateOf('ja'), LangDlState.done);
  });

  test('多个监听器互不覆盖：页面绑定时 AppState 的通知仍会收到', () async {
    // 真机 bug：资源页用 `onChanged = ...` 绑重绘，把 AppState 推通知栏的
    // 回调顶掉了，退出页面再置 null —— 语种在后台下时通知栏停在第一帧。
    final engine = _FakeEngine();
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja']);

    var appStateCalls = 0;
    var pageCalls = 0;
    void pageRepaint() => pageCalls++;
    hub.addListener(() => appStateCalls++); // AppState 先绑
    hub.addListener(pageRepaint); // 页面后绑

    await hub.startAll(const ['en']);

    expect(appStateCalls, greaterThan(0), reason: '通知栏那一路不能被页面顶掉');
    expect(pageCalls, greaterThan(0), reason: '页面也要重绘');

    // 页面销毁：只摘自己那一个，AppState 的必须还在。
    final before = appStateCalls;
    hub.removeListener(pageRepaint);
    await hub.startAll(const ['ja']);
    expect(appStateCalls, greaterThan(before), reason: '页面走了通知栏还得继续更新');
    expect(engine.downloads, ['en', 'ja']);
  });

  test('startAll：共因失败（noTraffic）立刻中止整批', () async {
    final engine = _FakeEngine(failures: {
      'ja': ModelDownloadOutcome.noTraffic,
    });
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja', 'ko']);

    await hub.startAll(const ['en', 'ja', 'ko']);

    expect(engine.downloads, ['en', 'ja'],
        reason: '网络到不了 CDN 时，后面的语种只会再失败一次，不该继续跑');
    expect(hub.batchDone, 1);
    expect(hub.stateOf('ja'), LangDlState.idle);
  });

  test('startAll：单语种偶发失败（stalled）跳过继续，不废掉整批', () async {
    final engine = _FakeEngine(failures: {
      'ja': ModelDownloadOutcome.stalled,
    });
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja', 'ko']);

    await hub.startAll(const ['en', 'ja', 'ko']);

    expect(engine.downloads, ['en', 'ja', 'ko'],
        reason: '第 2 个断流不该把第 3 个也丢掉');
    expect(hub.batchDone, 2);
    expect(hub.stateOf('ja'), LangDlState.idle);
  });

  test('设备级失败不进重试队列（重试一百次也是同一个结果）', () async {
    final engine = _FakeEngine(failures: {
      'ja': ModelDownloadOutcome.unsupported,
    });
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['ja']);

    await hub.startAll(const ['ja']);

    expect(hub.retryAttemptOf('ja'), 0);
  });

  test('可重试失败进自动重试队列，并回报轮次', () async {
    final engine = _FakeEngine(failures: {
      'ja': ModelDownloadOutcome.timeout,
    });
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['ja']);

    await hub.startAll(const ['ja']);

    expect(hub.retryAttemptOf('ja'), 1, reason: '第一次重试已排上');
    // 等它落定（20ms 后触发，仍然失败 → 不再排下一轮，因为 delays 只有一条）。
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(engine.downloads.where((c) => c == 'ja').length, greaterThan(1),
        reason: '重试要真的再下一次');
  });

  test('probe：已下载语种回写 done，未下载写 idle', () async {
    final engine = _FakeEngine(downloaded: {'en', 'ja'});
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja', 'ko']);

    await hub.probe();

    expect(hub.probed, isTrue);
    expect(hub.stateOf('en'), LangDlState.done);
    expect(hub.stateOf('ja'), LangDlState.done);
    expect(hub.stateOf('ko'), LangDlState.idle);
  });

  test('probe：引擎不可用时置 blocked，不把语种标成可下载', () async {
    final engine = _FakeEngine(available: false);
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en']);

    await hub.probe();

    expect(hub.probed, isFalse, reason: '没探成功就不能置位，否则状态会永久卡住');
    expect(hub.stateOf('en'), LangDlState.idle);
  });

  test('stopBatch：停止后续语种入队，但不打断当前这一个', () async {
    // GMS 在黑盒里跑，当前这个停不下来 —— 只能让它自己下完。
    // 这个测试固定住这个语义，免得以后被当成 bug「修」。
    final engine = _FakeEngine(delay: const Duration(milliseconds: 30));
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en', 'ja', 'ko']);

    final running = hub.startAll(const ['en', 'ja', 'ko']);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(hub.active, 'en');
    hub.stopBatch();
    await running;

    expect(engine.downloads, ['en'], reason: '第 2、3 个不该再开始');
    expect(hub.batchRunning, isFalse);
  });

  test('markMissing：本地校验发现模型没了，退回可下载', () async {
    final engine = _FakeEngine(downloaded: {'en'});
    final hub = makeHub(engine);
    hub.setProbeCodes(const ['en']);
    await hub.probe();
    expect(hub.stateOf('en'), LangDlState.done);

    hub.markMissing('en');
    expect(hub.stateOf('en'), LangDlState.idle);
  });
}
