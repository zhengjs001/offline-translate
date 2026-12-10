import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/lang_download_hub.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// 假引擎：只关心下载编排，翻译一律失败（本测试不跑翻译链路）。
class _FakeEngine implements TranslatorEngine {
  _FakeEngine({this.failAt, this.failure = ModelDownloadOutcome.noTraffic});

  /// 第几次下载返回失败（1 基）；null 表示全部成功。
  final int? failAt;
  final ModelDownloadOutcome failure;

  final List<String> downloads = [];
  final List<bool> forces = [];

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => false;

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async {
    downloads.add(targetLang);
    forces.add(force);
    if (failAt != null && downloads.length == failAt) return failure;
    return ModelDownloadOutcome.success;
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async => const TranslateResult.fail(TranslateFailure.unknown);

  @override
  Future<void> dispose() async {}
}

/// 2026-12-10：资源页的「按语种下载 / 一键下载全部」已随 ML Kit Translate 删除。
/// 队列实现本身仍留在 AppState（历史数据与注入测试用），这里改为直接测编排，
/// 不再因为页面没有那个按钮而挂死在 scrollUntilVisible 上。
void main() {
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  Future<(AppState, LangDownloadHub)> hubFor(_FakeEngine engine) async {
    final state = AppState();
    addTearDown(state.dispose);
    final hub = state.ensureLangHub(engine);
    await hub.probe();
    return (state, hub);
  }

  test('一键下载多语种：串行跑完所有未安装语种', () async {
    final engine = _FakeEngine();
    final (state, hub) = await hubFor(engine);
    final codes = Languages.available().map((l) => l.code).toList();
    await hub.startAll(codes);

    expect(engine.downloads.length, codes.length);
    expect(engine.downloads.toSet().length, engine.downloads.length, reason: '不应重复下载同一语种');
    expect(hub.busy, isFalse);
    state.langRetry.cancelAll();
  });

  test('一键下载多语种：遇到无流量立刻中止，不再空等后续语种', () async {
    final engine = _FakeEngine(failAt: 2);
    final (state, hub) = await hubFor(engine);
    await hub.startAll(Languages.available().map((l) => l.code).toList());

    expect(engine.downloads.length, 2, reason: '第 2 个语种 noTraffic 后应立刻停');
    expect(state.langRetry.isActive(engine.downloads.last), isTrue,
        reason: 'noTraffic 应该进重试队列，而不是让用户自己回来补点');
    state.langRetry.cancelAll();
  });

  test('一键下载多语种：引擎不可用时报降级而不是假装成功', () async {
    final engine = _FakeEngine(failAt: 1, failure: ModelDownloadOutcome.unsupported);
    final (state, hub) = await hubFor(engine);
    await hub.startAll(Languages.available().map((l) => l.code).toList());

    expect(engine.downloads.length, 1);
    expect(state.langRetry.isActive(engine.downloads.single), isFalse,
        reason: 'unsupported 重试一百次也是同一个结果');
    state.langRetry.cancelAll();
  });
}
