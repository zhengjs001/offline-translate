import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('kunjingai/system');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'online') return true;
      if (call.method == 'totalRamMb') return 8000;
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('NetworkProbe', () {
    test('online 方法走 kunjingai/system 通道，true 原样返回', () async {
      expect(await NetworkProbe.isOnline(), isTrue);
      expect(calls.map((c) => c.method), contains('online'));
    });

    test('平台返回 false（飞行模式）时如实返回 false', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => false);
      expect(await NetworkProbe.isOnline(), isFalse);
    });

    test('通道异常时返回 null（放行，不锁死下载）', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'NO_IMPL');
      });
      expect(await NetworkProbe.isOnline(), isNull);
    });
  });

  group('AppState 下载失败事件', () {
    late Directory dir;
    late _FakeStreamDownloader dl;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('yileme-net-');
      dl = _FakeStreamDownloader(dir);
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('引擎 failed → failureSeq 递增且记录错误码；同 id 同错误码不重复计数', () async {
      final state = AppState();
      // 通过 changes 流注入失败（与真实引擎 _dlSub 同一路径）。
      // seed 必须非空，否则 startDownload 走「源未配置」拦截、不会解锁失败提示。
      dl.seed = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 0,
      );
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});

      state.startDownload('asr'); // 解锁一次失败提示
      final task = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 0,
        state: DlState.failed,
        error: 'io',
      );
      dl.emit(task);
      await pumpEventQueue();

      expect(state.failureSeq, 1);
      expect(state.lastDownloadFailure, 'io');
      expect(state.lastDownloadFailureId, 'asr');
      expect(state.status('asr'), PkgStatus.idle, reason: '失败仍回 idle，但提示已记录');

      // 同一失败再次 emit（多文件包逐文件失败）不应重复弹。
      dl.emit(task);
      await pumpEventQueue();
      expect(state.failureSeq, 1);

      // 再次点下载 → 重新解锁 → 新失败算新事件。
      state.startDownload('asr');
      dl.emit(task);
      await pumpEventQueue();
      expect(state.failureSeq, 2);

      state.dispose();
    });

    test('attachDownloader 恢复的旧 failed 态不触发提示（_failureArmed 默认 false）', () async {
      final state = AppState();
      dl.seed = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 0,
        state: DlState.failed,
        error: 'io',
      );
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});

      expect(state.failureSeq, 0, reason: '启动恢复的历史失败不该弹提示');
      state.dispose();
    });
  });

  testWidgets('下载中途引擎 failed → 资源页弹「下载失败」提示', (tester) async {
    NetworkProbe.overrideForTest = () async => true;
    addTearDown(() => NetworkProbe.overrideForTest = null);
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final dir = Directory.systemTemp.createTempSync('yileme-warn-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final dl = _FakeStreamDownloader(dir);
    dl.seed = DlTask(
      id: 'asr.qwen3-asr-0.6b',
      url: Uri.parse('https://modelscope.cn/x'),
      sha256: null,
      totalBytes: 0,
    );
    final state = AppState();
    await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});
    addTearDown(state.dispose);

    await tester.pumpWidget(AppScope(
      state: state,
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('zh'),
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: const [
          AppStringsDelegate(),
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: ResourcesPage(engine: _NoopEngine()),
      ),
    ));
    await tester.pumpAndSettle();

    // 模拟真实链路：用户点下载 → 引擎中途 io 失败。
    state.startDownload('asr');
    dl.emit(DlTask(
      id: 'asr.qwen3-asr-0.6b',
      url: Uri.parse('https://modelscope.cn/x'),
      sha256: null,
      totalBytes: 0,
      state: DlState.failed,
      error: 'io',
    ));
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('当前无网络'), findsOneWidget,
        reason: '断网失败要弹有可读原因的提示，不能静默回 idle');
    await tester.pump(const Duration(seconds: 2)); // 等 toast 的 1.8s timer 结束
  });
}

class _NoopEngine implements TranslatorEngine {
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> isModelDownloaded(String targetLang) async => false;
  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async =>
      ModelDownloadOutcome.unsupported;
  @override
  Future<TranslateResult> translate(String text,
          {required String sourceLang, required String targetLang}) async =>
      const TranslateResult.fail(TranslateFailure.unknown);
  @override
  Future<void> dispose() async {}
}

/// 只提供 changes 流与最小 task 查询的假下载器，避开真实 IO。
class _FakeStreamDownloader extends ModelDownloader {
  _FakeStreamDownloader(Directory dir) : super(rootDir: dir);

  DlTask? seed;
  final _ctrl = StreamController<DlTask>.broadcast();

  @override
  Stream<DlTask> get changes => _ctrl.stream;

  @override
  DlTask? task(String id) => seed;

  @override
  Future<void> restore() async {}

  @override
  Future<void> dispose() async => _ctrl.close();

  @override
  Future<void> start(String id) async {}

  void emit(DlTask t) => _ctrl.add(t);
}
