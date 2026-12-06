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

  testWidgets('TC-RS-07 点 ML Kit 整行：选中后滚动到语种列表', (tester) async {
    await _pumpPage(tester, AppState());

    // 先切到 Qwen，确保后面确实发生了引擎切换。
    await tester.tap(find.text('ML Kit Translate').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Qwen3-0.6B').last);
    await tester.pumpAndSettle();
    expect(find.text('搜索语言名称或代码'), findsNothing);

    // 再点弹窗里 ML Kit 的整行空白（不是「按语种下载」按钮）。
    await tester.tap(find.text('Qwen3-0.6B').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('ML Kit Translate').last);
    await tester.pumpAndSettle();

    expect(find.text('搜索语言名称或代码'), findsOneWidget);
    // SingleChildScrollView 未显式传 controller 时 widget.controller 为 null，
    // 真正的滚动位置在 Scrollable 上。
    final scrollable = tester.widget<Scrollable>(find.byType(Scrollable).first);
    expect(scrollable.controller?.offset ?? 0, greaterThan(0), reason: '整行点击应滚动到语种列表');
    // 选 Qwen 时触发了桩进度 AppState._ensureTicker（350ms × 20 次），
    // 先让它跑到 done 自行取消，否则测试结束会报 pending timer。
    await tester.pump(const Duration(seconds: 8));
    await _drainToast(tester);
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

  testWidgets('TC-RS-21/22 语种模型被清理后退回下载态', (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    final engine = _FakeEngine()..modelDownloaded = true;
    await _pumpPage(tester, state, engine: engine);

    // 走「按语种下载」触发探测，59 个语种应有已下载态与「检查更新」。
    await tester.tap(find.text('ML Kit Translate').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mt-lang-btn-langs')));
    await tester.pumpAndSettle();
    final before = find.text('检查更新').evaluate().length;
    expect(before, greaterThan(0));

    // 模拟模型被 GMS 清理：重查返回 false。
    engine.modelDownloaded = false;
    await tester.tap(find.text('检查更新').first);
    await tester.pump();

    expect(find.text('本地文件缺失，请重新下载'), findsOneWidget);
    expect(find.text('检查更新').evaluate().length, before - 1,
        reason: '该语种应退回可重新下载态');
    await _drainToast(tester);
  });

  testWidgets('TC-RS-23 已下载的语种：进页面就显示已下载，不用先点一键下载全部', (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    final engine = _FakeEngine()..modelDownloaded = true;
    await _pumpPage(tester, state, engine: engine);

    // 真机反馈的 bug：语种其实已经下过了，重新打开资源页却满屏「下载」按钮，
    // 用户以为没下成功反复点。根因是探测只在「一键下载全部」里跑。
    // 进页面（探针走 postFrame）就该把已下载态渲染出来。
    expect(find.text('已下载'), findsWidgets, reason: '已下载语种应直接标已下载');
    expect(find.text('检查更新'), findsWidgets, reason: '已下载语种的操作按钮是「检查更新」');
  });

  testWidgets('TC-RS-24 全部语种已装时，一键下载全部直接提示且不重下', (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    final engine = _FakeEngine()..modelDownloaded = true;
    await _pumpPage(tester, state, engine: engine);

    // 资源页加了多语种 TTS 卡后，「一键下载全部」落到首屏之外，先滚进视口再点。
    final batch = find.text('一键下载全部');
    await tester.scrollUntilVisible(batch, 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(batch);
    await tester.pumpAndSettle();

    expect(find.text('所有语种都已下载'), findsOneWidget);
    // 探测是权威快照：全部已装 → todo 为空，不能把 59 个语种再下一遍。
    expect(find.textContaining('下载中'), findsNothing, reason: '不该起批量下载');
    await _drainToast(tester);
  });
}
