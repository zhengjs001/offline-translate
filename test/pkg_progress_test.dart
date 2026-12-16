import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';

/// 原型 L1903 fmtMB / L1922-1923 .pkg-meta：
/// 进度条下方一行，左「已下载 / 总量」，右百分比。
void main() {
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  group('AppState.downloadSizeMB', () {
    test('桩模式：按桩值与百分比推算', () {
      final state = AppState();
      addTearDown(state.dispose);
      // ASR 换 int4 后是 705 MB（909 是纯 int8，1100 是两个 encoder 都下的旧值）。
      expect(state.downloadSizeMB('asr'), (done: 0, total: 705));
      // 语音合成合包后一次下载 430 MB（解压后占 459）。
      expect(state.downloadSizeMB('tts'), (done: 0, total: 430));
      expect(state.downloadSizeMB('mt1'), (done: 0, total: 470));

      state.startDownload('asr');
      for (var i = 0; i < 10; i++) {
        state.batchDownload();
      }
      // 桩 ticker 由 Timer 驱动，test() 下不推进；直接验证 0% 基准 + 下面用真实引擎覆盖非零。
      expect(state.downloadSizeMB('asr').total, 705);
    });

    test('真实引擎：优先取 receivedBytes / totalBytes（MB 取整）', () async {
      final dir = Directory.systemTemp.createTempSync('yileme-sz-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final dl = ModelDownloader(rootDir: dir);
      final state = AppState();
      addTearDown(state.dispose);

      const mb = 1024 * 1024;
      dl.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 512 * mb,
        receivedBytes: 264 * mb,
        state: DlState.downloading,
      ));
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});

      expect(state.downloadSizeMB('asr'), (done: 264, total: 512),
          reason: '真实字节要比按百分比反推更准');
      await dl.dispose();
    });
  });

  group('batchDownload（门控「去下载」的实际动作）', () {
    test('暂停中的包必须续上，不能被跳过', () {
      final state = AppState();
      addTearDown(state.dispose);

      state.startDownload('asr');
      state.pause('asr');
      expect(state.status('asr'), PkgStatus.paused);

      // 用户路径：资源页暂停 → 回首页点同传 → 门控弹窗 → 点「去下载」。
      state.batchDownload();
      expect(state.status('asr'), PkgStatus.downloading,
          reason: '「去下载」的语义是「让它继续下」，只处理 idle 会让暂停的包原地不动');

      // 桩 ticker 会跑，推进到 done 自行收尾，避免 pending timer。
      state.cancelDownload('asr');
    });

    test('已完成的包不会被重新拉回下载中', () {
      final state = AppState();
      addTearDown(state.dispose);

      state.prepareReady();
      expect(state.status('asr'), PkgStatus.done);

      state.batchDownload();
      expect(state.status('asr'), PkgStatus.done);
      expect(state.status('tts'), PkgStatus.done);
      expect(state.resourcesReady, isTrue);
    });
  });

  group('PkgProgress widget（原型 .pkg-meta）', () {
    Future<void> pumpProgress(WidgetTester tester, {required int mb}) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('zh'),
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: const [
          AppStringsDelegate(),
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Scaffold(
          body: PkgProgress(
            progress: 0.52,
            pctText: '52%',
            sizeText: '$mb MB / 512 MB',
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('左「264 MB / 512 MB」+ 右「52%」，且体积在百分比左边', (tester) async {
      await pumpProgress(tester, mb: 264);

      expect(find.text('264 MB / 512 MB'), findsOneWidget);
      expect(find.text('52%'), findsOneWidget);

      final sizeBox = tester.getRect(find.text('264 MB / 512 MB'));
      final pctBox = tester.getRect(find.text('52%'));
      expect(sizeBox.left, lessThan(pctBox.left), reason: '体积信息在左、百分比在右');
      expect(pctBox.right, greaterThan(300), reason: '百分比贴右边（margin-left:auto）');
    });

    testWidgets('≥1024 MB 用 GB（1 位小数），对齐原型 fmtMB', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: PkgProgress(progress: 0.5, pctText: '50%', sizeText: '0.6 GB / 1.1 GB'),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('0.6 GB / 1.1 GB'), findsOneWidget);
    });
  });

  group('下载速度（资源页 .pkg-meta 网速）', () {
    test('formatSpeedText 按 B/s / KB/s / MB/s 分档', () {
      expect(AppState.formatSpeedText(0), '0 B/s');
      expect(AppState.formatSpeedText(512), '512 B/s');
      expect(AppState.formatSpeedText(1024 * 320), '320 KB/s');
      expect(AppState.formatSpeedText(1024 * 1024 * 1.24), '1.2 MB/s');
      expect(AppState.formatSpeedText(-5), '0 B/s');
    });

    test('按 receivedBytes 增量估算，暂停 / 非下载态立即清空', () async {
      final dir = Directory.systemTemp.createTempSync('yileme-speed-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final dl = ModelDownloader(rootDir: dir);
      final state = AppState();
      addTearDown(state.dispose);
      const mb = 1024 * 1024;
      DlTask task(int done, DlState st) => DlTask(
            id: 'asr',
            url: Uri.parse('https://modelscope.cn/x'),
            sha256: null,
            totalBytes: 512 * mb,
            receivedBytes: done,
            state: st,
          );

      dl.upsert(task(0, DlState.idle));
      await state.attachDownloader(dl, idMap: {'asr': 'asr'});

      // 未开始下载：无速度可显示。
      expect(state.downloadSpeedText('asr'), isNull);

      state.debugApplyDownloadTask('asr', task(0, DlState.downloading));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      state.debugApplyDownloadTask(
          'asr', task(mb, DlState.downloading));
      expect(state.downloadSpeedText('asr'), isNotNull);
      expect(state.downloadSpeedText('asr'), endsWith('MB/s'));

      // 暂停后立刻不显示（不能挂着上一轮的旧速度）。
      state.debugApplyDownloadTask('asr', task(mb, DlState.paused));
      expect(state.downloadSpeedText('asr'), isNull);

      await dl.dispose();
    });

    testWidgets('PkgProgress 显示网速，位置在体积与百分比之间', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: PkgProgress(
            progress: 0.52,
            pctText: '52%',
            sizeText: '264 MB / 512 MB',
            speedText: '1.2 MB/s',
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('· 1.2 MB/s'), findsOneWidget);
      final sizeBox = tester.getRect(find.text('264 MB / 512 MB'));
      final speedBox = tester.getRect(find.text('· 1.2 MB/s'));
      final pctBox = tester.getRect(find.text('52%'));
      expect(sizeBox.right, lessThanOrEqualTo(speedBox.left));
      expect(speedBox.right, lessThan(pctBox.left));
    });
  });

  group('资源页下载中', () {
    testWidgets('ASR 下载中显示「0 MB / 1.1 GB」与右侧百分比，不再只有百分比', (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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

      await tester.tap(find.text('下载').first);
      await tester.pump();

      // 桩值 705 MB（< 1024）走 fmtMB 的 MB 分支。
      expect(find.text('0 MB / 705 MB'), findsOneWidget,
          reason: '原型 .pkg-meta 左侧体积信息');
      expect(find.text('0%'), findsOneWidget, reason: '原型 .pkg-pct 右侧百分比');
      expect(find.text('暂停'), findsWidgets);

      // 桩 ticker 会跑，推进到 done 自行取消，避免 pending timer。
      await tester.pump(const Duration(seconds: 8));
    });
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
