import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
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

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

DlTask _multiTask(String id, List<DlFile> files) {
  final total = files.fold<int>(0, (s, f) => s + f.size);
  return DlTask(
    id: id,
    url: Uri.parse('https://modelscope.cn/models/zhengjs008/yileme-pkgs/resolve/master/'),
    sha256: null,
    totalBytes: total,
    state: DlState.done,
    receivedBytes: total,
    files: files,
  );
}

DlTask _singleTask(String id, List<int> bytes) => DlTask(
      id: id,
      url: Uri.parse('https://modelscope.cn/models/zhengjs008/yileme-pkgs/resolve/master/$id.bin'),
      sha256: _sha(bytes),
      totalBytes: bytes.length,
      state: DlState.done,
      receivedBytes: bytes.length,
    );

/// testWidgets 跑在 fake_async 下，dart:io 不会推进（Directory.exists /
/// File.openRead 都挂起），所以页面层只注入校验结果，验证 UI 响应；
/// 真实流式 SHA256 与状态回退由上面的纯单测覆盖。
class _VerifyAppState extends AppState {
  _VerifyAppState(this.result);

  final PackageIntegrity result;
  int calls = 0;

  @override
  Future<PackageIntegrity> verifyPackage(String uiId) async {
    calls++;
    return result;
  }
}

/// 可控完成时机的假状态：验证「校验中」锁按钮（TC-RS-19）。
class _SlowVerifyAppState extends AppState {
  final Completer<PackageIntegrity> completer = Completer<PackageIntegrity>();
  int calls = 0;

  @override
  Future<PackageIntegrity> verifyPackage(String uiId) {
    calls++;
    return completer.future;
  }
}

/// 语种下载编排不参与本文件的断言，翻译一律失败即可。
class _FakeEngine implements TranslatorEngine {
  /// 探测 / 重查时返回；测试里可在运行时翻转以模拟模型被清理。
  bool modelDownloaded = false;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => modelDownloaded;

  @override
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false}) async =>
      ModelDownloadOutcome.success;

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async =>
      const TranslateResult.fail(TranslateFailure.unknown);

  @override
  Future<void> dispose() async {}
}

Future<void> _pumpPage(WidgetTester tester, AppState state, {TranslatorEngine? engine}) async {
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
      home: ResourcesPage(engine: engine ?? _FakeEngine()),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _drainToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

void main() {
  late Directory dir;
  late ModelDownloader downloader;

  // 下载前网络探测 / 下载中轮询在 fake_async 下都会卡住 pumpAndSettle，
  // 本文件只测资源页交互与校验，一律视为在线。
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yileme-verify-');
    downloader = ModelDownloader(rootDir: dir);
  });

  tearDown(() async {
    await downloader.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  // ---------------------------------------------------------------------------
  // 引擎层：本地完整性校验的四种结果
  // ---------------------------------------------------------------------------

  test('多文件包齐全且 SHA256 一致 → ok', () async {
    final a = List<int>.filled(64, 1);
    final b = List<int>.filled(128, 2);
    downloader.upsert(_multiTask('pkg', [
      DlFile(path: 'a.onnx', size: a.length, sha256: _sha(a)),
      DlFile(path: 'a.onnx.data', size: b.length, sha256: _sha(b)),
    ]));
    final f1 = File('${dir.path}/pkg/a.onnx');
    await f1.create(recursive: true);
    await f1.writeAsBytes(a);
    await File('${dir.path}/pkg/a.onnx.data').writeAsBytes(b);

    expect(await downloader.verify('pkg'), PackageIntegrity.ok);
  });

  test('多文件包缺文件 → missing', () async {
    final a = List<int>.filled(32, 3);
    downloader.upsert(_multiTask('pkg', [
      DlFile(path: 'a.onnx', size: a.length, sha256: _sha(a)),
      DlFile(path: 'a.onnx.data', size: 64, sha256: _sha(List<int>.filled(64, 4))),
    ]));
    final f1 = File('${dir.path}/pkg/a.onnx');
    await f1.create(recursive: true);
    await f1.writeAsBytes(a);

    expect(await downloader.verify('pkg'), PackageIntegrity.missing);
  });

  test('多文件包 SHA256 不符 → damaged', () async {
    final a = List<int>.filled(32, 5);
    downloader.upsert(_multiTask('pkg', [
      DlFile(path: 'a.onnx', size: a.length, sha256: _sha(a)),
    ]));
    final f1 = File('${dir.path}/pkg/a.onnx');
    await f1.create(recursive: true);
    await f1.writeAsBytes(List<int>.filled(32, 6)); // 体积相同但内容被改

    expect(await downloader.verify('pkg'), PackageIntegrity.damaged);
  });

  test('多文件包体积不符 → damaged', () async {
    final a = List<int>.filled(32, 7);
    downloader.upsert(_multiTask('pkg', [
      DlFile(path: 'a.onnx', size: a.length, sha256: _sha(a)),
    ]));
    final f1 = File('${dir.path}/pkg/a.onnx');
    await f1.create(recursive: true);
    await f1.writeAsBytes(List<int>.filled(16, 7)); // 截断

    expect(await downloader.verify('pkg'), PackageIntegrity.damaged);
  });

  test('单文件包完好 → ok；未完成任务 → unknown', () async {
    final bytes = List<int>.filled(48, 8);
    downloader.upsert(_singleTask('one', bytes));
    await File('${dir.path}/one.bin').writeAsBytes(bytes);
    expect(await downloader.verify('one'), PackageIntegrity.ok);

    downloader.upsert(DlTask(
      id: 'pending',
      url: Uri.parse('https://example.test/pending'),
      sha256: _sha(bytes),
      totalBytes: bytes.length,
    ));
    expect(await downloader.verify('pending'), PackageIntegrity.unknown);
    expect(await downloader.verify('no-such-task'), PackageIntegrity.unknown);
  });

  test('AppState：校验发现损坏后退回 idle，用户可直接重新下载', () async {
    final bytes = List<int>.filled(32, 9);
    downloader.upsert(_singleTask('engine-asr', bytes));
    await File('${dir.path}/engine-asr.bin').writeAsBytes(List<int>.filled(32, 1));

    final state = AppState();
    addTearDown(state.dispose);
    await state.attachDownloader(downloader, idMap: {'asr': 'engine-asr'});
    expect(state.status('asr'), PkgStatus.done);

    expect(await state.verifyPackage('asr'), PackageIntegrity.damaged);
    expect(state.status('asr'), PkgStatus.idle);

    // 桩模式（没接引擎）返回 unknown，不把演示数据判成损坏。
    final stub = AppState();
    addTearDown(stub.dispose);
    expect(await stub.verifyPackage('asr'), PackageIntegrity.unknown);
  });

  // ---------------------------------------------------------------------------
  // 页面层：TC-RS-07 / 检查更新
  // ---------------------------------------------------------------------------

  testWidgets('TC-RS-07 资源页不再有引擎选择器与按语种下载', (tester) async {
    final state = AppState();
    await _pumpPage(tester, state);

    // 12-13 改版：分区标题右侧型号已删，MT 只剩单引擎、无选择器。
    expect(find.text('Qwen3-0.6B'), findsNothing);
    expect(find.text('选择翻译引擎'), findsNothing);
    expect(find.text('ML Kit Translate'), findsNothing);
    expect(find.text('搜索语言名称或代码'), findsNothing);
    expect(find.text('按语种下载'), findsNothing);
  });

  testWidgets('检查更新：校验损坏时给出明确提示', (tester) async {
    final state = _VerifyAppState(PackageIntegrity.damaged)..prepareReady();
    addTearDown(state.dispose);
    await _pumpPage(tester, state);

    await tester.tap(find.text('检查更新').first);
    await tester.pump();

    expect(find.text('本地文件已损坏，请重新下载'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('检查更新：桩模式保持原型「已是最新版本」提示', (tester) async {
    final state = AppState();
    state.prepareReady();
    await _pumpPage(tester, state);

    await tester.tap(find.text('检查更新').first);
    await tester.pump();

    expect(find.text('已是最新版本'), findsOneWidget);
    await _drainToast(tester);
  });

  // ---------------------------------------------------------------------------
  // TC-RS-16~23：检查更新的各结果分支
  // ---------------------------------------------------------------------------

  testWidgets('TC-RS-16 本地齐全：提示校验通过且保持已下载', (tester) async {
    final state = _VerifyAppState(PackageIntegrity.ok)..prepareReady();
    addTearDown(state.dispose);
    await _pumpPage(tester, state);

    await tester.tap(find.text('检查更新').first);
    await tester.pump();

    expect(find.text('本地文件校验通过'), findsOneWidget);
    expect(state.status('asr'), PkgStatus.done);
    await _drainToast(tester);
  });

  testWidgets('TC-RS-17 文件缺失：提示缺失并退回下载态', (tester) async {
    final state = _VerifyAppState(PackageIntegrity.missing)..prepareReady();
    addTearDown(state.dispose);
    await _pumpPage(tester, state);

    await tester.tap(find.text('检查更新').first);
    await tester.pump();

    expect(find.text('本地文件缺失，请重新下载'), findsOneWidget);
    expect(state.calls, 1);
    await _drainToast(tester);
  });

  testWidgets('TC-RS-19 校验中锁按钮，不重复启动校验', (tester) async {
    final state = _SlowVerifyAppState()..prepareReady();
    addTearDown(state.dispose);
    await _pumpPage(tester, state);

    await tester.tap(find.text('检查更新').first);
    await tester.pump();
    expect(find.text('校验中…'), findsOneWidget);
    expect(state.calls, 1);

    // enabled=false：再点不应触发第二次校验。
    await tester.tap(find.text('校验中…').first);
    await tester.pump();
    expect(state.calls, 1);

    state.completer.complete(PackageIntegrity.ok);
    await tester.pumpAndSettle();
    expect(find.text('本地文件校验通过'), findsOneWidget);
    await _drainToast(tester);
  });

  testWidgets('资源页不再有按语种下载入口（方案 14）', (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    final engine = _FakeEngine()..modelDownloaded = true;
    await _pumpPage(tester, state, engine: engine);

    // 12-13 改版：标题型号已删。
    expect(find.text('Qwen3-0.6B'), findsNothing);
    expect(find.text('搜索语言名称或代码'), findsNothing);
    expect(find.text('按语种下载'), findsNothing);
    expect(find.text('一键下载全部'), findsNothing);
    expect(find.text('选择翻译引擎'), findsNothing);
  });

  // ---------------------------------------------------------------------------
  // 12-12 P10：收尾校验要显示「校验中」，不再伪装成 100% 下载中
  // ---------------------------------------------------------------------------

  test('AppState：DlState.verifying 不再压成 downloading', () async {
    downloader.upsert(
      DlTask(
        id: 'engine-asr',
        url: Uri.parse('https://example.invalid/asr/manifest.json'),
        sha256: null,
        totalBytes: 100,
        state: DlState.verifying,
        receivedBytes: 100,
      ),
    );
    final state = AppState();
    addTearDown(state.dispose);
    await state.attachDownloader(downloader, idMap: {'asr': 'engine-asr'});
    expect(state.status('asr'), PkgStatus.verifying);
  });

  testWidgets('资源页：校验中显示「校验中…」，不提供暂停按钮', (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    state.setPkgStatusForTest('asr', PkgStatus.verifying);
    await _pumpPage(tester, state);

    expect(find.text('校验中…'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('取消'), findsWidgets);
  });

  testWidgets('资源页：downloading 且 100% 也按收尾显示「校验中…」', (tester) async {
    // 真机现场：整包收尾期间引擎 state 仍是 downloading、receivedBytes 已到 total，
    // DlState.verifying 只是逐文件 SHA 的毫秒级瞬态，光靠状态映射抓不到这个窗口。
    final state = AppState();
    addTearDown(state.dispose);
    state.setPkgStatusForTest('asr', PkgStatus.downloading, progress: 100);
    await _pumpPage(tester, state);

    expect(find.text('校验中…'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('取消'), findsWidgets);
  });
}
