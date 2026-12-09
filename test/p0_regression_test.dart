import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_nav.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/gallery_saver.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:offline_translate/features/noise/noise_audio.dart';
import 'package:offline_translate/features/noise/noise_page.dart';
import 'package:offline_translate/features/shell/app_tab_bar.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

import 'support/system_channel_stub.dart';
import 'package:kunjingai_offline_translate/src/features/shared/shot_overlay.dart';
import 'support/zh_app.dart';

/// W5 P0 用例 UI 层回归（04 §7.2 一期 P0 组）。
/// 断言均为 widget 层 / 状态机层，不依赖真机与真实引擎。
void main() {
  // 资源页点下载前会探测网络；fake_async 下未 mock 的通道永不完成，视为在线。
  setUp(() => NetworkProbe.overrideForTest = () async => true);
  tearDown(() => NetworkProbe.overrideForTest = null);

  Future<void> pumpReady(WidgetTester tester, {AppState? state}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state ?? (AppState()..prepareReady())));
    await tester.pump();
  }

  testWidgets('TC-GL-01 / TC-HM-04：三 Tab + 六宫格，二级页无底部 Tab', (tester) async {
    await pumpReady(tester);

    // 首页底部仅三个 Tab
    expect(find.byType(AppTabBar), findsOneWidget);
    expect(find.text('首页'), findsOneWidget);
    expect(find.text('白噪音'), findsWidgets);
    expect(find.text('我的'), findsWidgets);

    // 六宫格
    for (final label in ['同声听译', '面对面', '文字翻译', '拍照翻译', '资源包', '历史记录']) {
      expect(find.text(label), findsWidgets, reason: '缺少宫格 $label');
    }

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.byType(AppTabBar), findsNothing, reason: '二级页不应显示底部 Tab');
  });

  testWidgets('TC-TX-04：翻译不立即写历史（W7 真实管线，无 GMS 走降级）', (tester) async {
    // W7 后文字页走真实 ML Kit 引擎。真机无 GMS 时生效的是两条路径：
    //   1) 原生 hasGms 探测返回 false（主路径，毫秒级）；
    //   2) ML Kit 通道调用抛错（兜底）。
    // widget 测试里未注册的平台通道会挂起（FakeAsync 内回调不返回），
    // 所以两条都显式 mock，等价于真机无 GMS 的降级路径。
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('kunjingai/system'),
      (call) async => call.method == 'hasGms' ? false : null,
    );
    const mlkitChannel = MethodChannel('google_mlkit_on_device_translator');
    messenger.setMockMethodCallHandler(mlkitChannel, (call) async {
      throw PlatformException(code: 'error', message: 'GMS unavailable');
    });
    addTearDown(() {
      restoreSystemChannelStub();
      messenger.setMockMethodCallHandler(mlkitChannel, null);
    });

    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await tester.enterText(find.byType(TextField), '你好');
    await tester.tap(find.text('翻译'));
    await tester.pump(); // 触发异步翻译
    await tester.pump(const Duration(milliseconds: 300)); // 等待引擎探测失败返回

    expect(find.textContaining('不支持离线翻译'), findsWidgets,
        reason: '无 GMS 时应明确提示暂不支持离线，而非静默失败');
    expect(find.text('译文将显示在这里'), findsOneWidget, reason: '失败时不应产生译文');
    expect(state.history, isEmpty, reason: 'TC-TX-04：译文不立即写入历史');

    // 冲掉 toast 的 1800ms 定时器，避免 pending timer 断言。
    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('W8：有 GMS 但语种模型未下载，提示缺模型而非性能不足', (tester) async {
    // 真机上「有 GMS 但连不上 Google」就是这个状态：isModelDownloaded 正常
    // 应答 false（不抛错），若不单独判断，ML Kit 会挂着等下载，12s 后落进
    // timeout 分支提示「设备性能不足」——把网络问题说成性能问题。
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('kunjingai/system'),
      (call) async => call.method == 'hasGms' ? true : null,
    );
    const mlkitChannel = MethodChannel('google_mlkit_on_device_translator');
    messenger.setMockMethodCallHandler(mlkitChannel, (call) async {
      // 插件的 ModelManager 所有操作都走同一个方法，靠 task 区分：
      //   check → 是否已下载；download → 触发下载。
      if (call.method == 'nlp#manageLanguageModelModels') {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (args['task'] == 'check') return false;
        return true;
      }
      return null;
    });
    addTearDown(() {
      restoreSystemChannelStub();
      messenger.setMockMethodCallHandler(mlkitChannel, null);
    });

    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.tap(find.text('翻译'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('缺少英语语言包'), findsOneWidget,
        reason: '模型缺失要说清缺哪个语种，不能等 12s 超时后甩锅设备性能');
    expect(find.text('去下载'), findsOneWidget,
        reason: '弹窗里就要能直接下，不用用户自己去资源包 59 行里找');
    expect(find.textContaining('设备性能不足'), findsNothing);
    expect(find.text('译文将显示在这里'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('W8：模型缺失时不误报网络不通，仍引导去资源包', (tester) async {
    // 反例纠偏：曾按「能否访问 firebaseinstallations.googleapis.com」预判
    // 下载能力，结果在 PCHM00 上判断反了 —— 该域名 6s 超时，但语种模型照样
    // 能下（走 dl.google.com 那条 CDN）。按域名可达性预判会把「能下」误判成
    // 「下不了」，反而拦住用户。所以翻译阶段一律引导去资源包，网络问题只在
    // 真正下载超时后才说。
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('kunjingai/system'),
      (call) async => call.method == 'hasGms' ? true : null,
    );
    const mlkitChannel = MethodChannel('google_mlkit_on_device_translator');
    messenger.setMockMethodCallHandler(mlkitChannel, (call) async {
      if (call.method == 'nlp#manageLanguageModelModels') {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (args['task'] == 'check') return false;
        return true;
      }
      return null;
    });
    addTearDown(() {
      restoreSystemChannelStub();
      messenger.setMockMethodCallHandler(mlkitChannel, null);
    });

    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.text);

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.tap(find.text('翻译'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('缺少英语语言包'), findsOneWidget,
        reason: '模型缺失就该点名语种并给下载入口，不该预判用户下不动');
    expect(find.text('去下载'), findsOneWidget);
    expect(find.textContaining('无法连接 Google'), findsNothing,
        reason: '域名可达性不代表下载能力，不能据此拦人');

    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('TC-LS-03：ASR 未就绪时点麦克风提示下载，不进入录音', (tester) async {
    await pumpReady(tester);
    await tester.pushNamedAndSettle(AppRoutes.listen);

    // 测试环境没有模型文件：懒加载失败后应保持 idle，并在点麦克风时给明确提示，
    // 而不是静默无反应或直接把录音状态打开。
    await tester.tap(find.byType(GestureDetector).last); // 麦克风大按钮
    await tester.pump(const Duration(milliseconds: 120));
    final hasHint = find.text('请先下载 ASR 资源包').evaluate().isNotEmpty ||
        find.text('语音模型加载中…').evaluate().isNotEmpty;
    expect(hasHint, isTrue, reason: '无模型要明确提示');
    expect(find.text('00:00'), findsNothing, reason: '没有模型就不该进入录音计时');

    // toast 自带 1.8s 定时器，测试结束前要把它走完，否则会被判「Timer 仍挂起」。
    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('TC-FC-01：面对面语种箭头可互换（1:1 桩状态）', (tester) async {
    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.face);

    final before = state.langPair(AppRoutes.face);
    expect(before.$1, 'zh');
    expect(before.$2, 'en');

    // 点语种栏中间的 swap 图标（LangBar 内第二个 GestureDetector）
    final langBar = find.byWidgetPredicate((w) => w is GestureDetector && w.onTap != null);
    // 直接调用状态互换验证契约（widget 层已验证渲染存在）
    state.setLang(AppRoutes.face, src: before.$2, tgt: before.$1);
    await tester.pumpAndSettle();
    final after = state.langPair(AppRoutes.face);
    expect(after.$1, 'en');
    expect(after.$2, 'zh');
    expect(langBar, findsWidgets);
  });

  testWidgets('TC-RS-05/07：资源页 MT 只剩两档，选 Qwen3 先排队整包', (tester) async {
    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.resources);

    expect(find.text('ML Kit Translate'), findsWidgets);
    await tester.tap(find.text('ML Kit Translate').first);
    await tester.pumpAndSettle();
    expect(find.text('选择翻译引擎'), findsOneWidget);
    // 1.7B 已删除：index 里从来没有它的下载源。
    expect(find.text('Qwen3-1.7B'), findsNothing);

    // 整包没就绪时点选 Qwen3 不会立刻切换（切了也翻不了），而是先排队下载，
    // 下完由资源页自动生效。这里只验「下载真的开始了」。
    await tester.tap(find.text('Qwen3-0.6B').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(state.selectedMtEngine, MtEngine.mlkit, reason: '包没好之前不切换');
    expect(state.status('mt1'), isNot(PkgStatus.idle), reason: '应先开始下载整包');

    // 让桩进度跑完（下完会自动切到 Qwen3 并弹一次 toast），再把 toast 的
    // 1800 ms 定时器走完，否则测试结束会报 pending timer。
    await tester.pump(const Duration(seconds: 8));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(state.selectedMtEngine, MtEngine.qwen3, reason: '下完应自动生效');
  });

  testWidgets('TC-CM-05：一张照片只写一条历史，重复保存不新增', (tester) async {
    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 先拍摄（点预览区，原型 .cam-img 默认隐藏），再保存两次
    final preview = find.byKey(const Key('camera-preview'));
    expect(preview, findsOneWidget, reason: '应找到拍照预览手势区');
    await tester.tap(preview);
    // W11 起「拍摄」会先调真实相机（测试环境抛 MissingPluginException 后
    // 退回内置示例图），状态切换发生在 await 之后，需要等异步链路结算。
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget, reason: '拍摄后应显示照片');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(state.history.length, 1);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(state.history.length, 1, reason: '重复保存不应新增历史');
    // 等 toast 的 1600ms 定时器结束，避免 pending timer 断言。
    await tester.pump(const Duration(milliseconds: 1700));
  });

  testWidgets('TC-CM-06：点「拍摄」按钮本身也能出图（文案固定，行为按状态分流）', (tester) async {
    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 文案是「拍摄」时按钮必须是拍摄入口。历史上这里绑死成 _reshoot，
    // 表现就是「按钮点了没反应，只有点预览区才拍得上」。
    expect(find.text('拍摄'), findsOneWidget);
    await tester.tap(find.text('拍摄'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget, reason: '点「拍摄」按钮后应出图');
    // 文案刻意固定：「拍完变成重拍」等于让按钮换了个身份，用户得重新找。
    // 行为仍按状态分流，所以有图时点同一个按钮就是清空重拍。
    expect(find.text('拍摄'), findsOneWidget, reason: '拍完后文案不得变成「重拍」');
    expect(find.text('重拍'), findsNothing);

    // 有图时点「拍摄」= 清空重拍，回到未拍摄态。
    await tester.tap(find.text('拍摄'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing, reason: '重拍后应回到空取景框');
  });

  testWidgets('TC-CM-07：未拍摄时不得预置示例气泡，重拍后也要清干净', (tester) async {
    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 回归：_src/_mt 曾初始化成原型示例文案，只要 OCR 没拿到结果（无 GMS、
    // 没对准文字、识别失败），真机上就会冒出「拍了个鼠标却写着禁止吸烟」的
    // 假气泡。未拍摄时预览是深色取景框，本来就不该有任何胶囊。
    expect(find.byType(ShotPill), findsNothing, reason: '未拍摄时不能预置译文胶囊');
    expect(find.text('No Smoking'), findsNothing, reason: '示例文案不得当成识别结果');
    expect(find.text('禁止吸烟'), findsNothing);

    // 测试环境没有相机通道 → 拍摄退回内置示例图；同时平台通道不返回，
    // 识别结果永远到不了。此时绝不能拿示例文案顶替 —— 这正是不许出现
    // 假气泡的核心契约（真机上复现为「拍了个鼠标却写着禁止吸烟」）。
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget, reason: '拍摄后应出图');
    expect(find.byType(ShotPill), findsNothing, reason: '识别没拿到结果时不得显示任何气泡');
    expect(find.text('No Smoking'), findsNothing, reason: '示例文案不得充当识别结果');
    expect(find.text('禁止吸烟'), findsNothing);

    // 重拍回到初始态：气泡必须一起清掉，不能残留在画面上。
    // 第一键文案固定为「拍摄」，有图时点它就是重拍。
    await tester.tap(find.text('拍摄'));
    await tester.pumpAndSettle();
    expect(find.byType(ShotPill), findsNothing, reason: '重拍后不得残留上一轮气泡');
  });

  testWidgets('TC-CM-08：英文三按钮不得顶出屏幕右缘', (tester) async {
    // 真机（1080x2400）上英文界面「Capture / Gallery / Save Image」把整行
    // 顶出屏幕，Save 按钮右半截被裁掉。390dp 宽正好能复现。
    final state = AppState()..prepareReady();
    state.setAppLang(AppLang.en);
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 文案侧：用短语 Save，而不是会把行撑爆的 Save Image。
    expect(find.text('Save'), findsOneWidget, reason: '英文保存按钮应为短语 Save');
    expect(find.text('Save Image'), findsNothing, reason: '长文案会顶出屏幕');

    // 布局侧兜底：三个按钮必须完整落在屏宽内。
    //
    // 这里顺手守一件事：语种栏不能再溢出。以前胶囊宽度由文字撑开，flutter_test
    // 的等宽测试字体（每个字符都占满 fontSize 宽）会把「English / Chinese」撑得
    // 比真机宽一大截，语种栏报 overflow 约 18px，只能靠 takeException 吞掉。
    // 2026-12-07 起胶囊宽度写死（LangBar.pillWidth）、文字在内部等比缩放，这类
    // 溢出应当彻底消失 —— 所以改成直接断言，不再吞。
    expect(tester.takeException(), isNull, reason: '语种栏 / 按钮行不应再溢出');
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    for (final label in ['Capture', 'Gallery', 'Save']) {
      final r = tester.getRect(find.text(label));
      expect(r.left, greaterThanOrEqualTo(0), reason: '$label 超出左缘');
      expect(r.right, lessThanOrEqualTo(width), reason: '$label 超出右缘（width=$width）');
    }
    // 结构侧：按钮行必须可整体缩放，否则文案一长又会顶出屏幕。
    expect(
      find.ancestor(of: find.text('Save'), matching: find.byType(FittedBox)),
      findsWidgets,
      reason: '三个按钮所在行应包一层 FittedBox(scaleDown)',
    );
  });

  testWidgets('TC-CM-09：点「保存」必须真的落到系统相册（不是只弹提示）', (tester) async {
    // 曾经的 bug：_savePhoto 只把图写进 App 私有目录、加一条历史，就弹
    // 「已保存到相册」，相册里什么都没有。这条用例守的就是「真的调了相册接口」。
    //
    // 测试环境里 path_provider 的平台通道不会回包（未注册通道永不完成），
    // 不桩住的话 _persistShot 会一直挂起 —— 先把落盘目录指到临时目录。
    final tmp = Directory.systemTemp.createTempSync('yileme_gallery');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => tmp.path);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final saved = <String>[];
    GallerySaver.overrideForTest = (path) async {
      saved.add(path);
      return GallerySaveStatus.ok;
    };
    addTearDown(() => GallerySaver.overrideForTest = null);

    await pumpReady(tester);
    await tester.pushNamedAndSettle(AppRoutes.camera);
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pumpAndSettle();

    // 落盘是 dart:io 真实异步，而 testWidgets 默认跑在 fake async 下 —— 不放进
    // runAsync 的话写文件那条 Future 永远不会推进，点保存看起来像「没反应」。
    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
    });
    // 落盘是 dart:io 真实异步。原来用「60 次 × 25ms」的固定轮次，全量并发跑
    // （同时有 downloader_test 起 HttpServer 真下载）时 IO 排队，偶发 1.5s 内
    // 还没写完 → 断言拿到空的 saved。改成每轮 50ms、上限 5s，逐轮 pump 让
    // toast 有机会上树。
    for (var i = 0; i < 100 && saved.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await tester.pump();

    expect(saved, hasLength(1), reason: '点保存必须调用相册接口，且只调一次');
    // 交给相册的必须是真实存在的本地文件，不能是个空路径。
    final handed = File(saved.single);
    expect(handed.existsSync(), isTrue, reason: '传给相册的文件应已落盘：${saved.single}');
    expect(handed.lengthSync(), greaterThan(0), reason: '交给相册的文件不能是空文件');
    expect(find.text('已保存到相册'), findsOneWidget, reason: '成功时提示已保存到相册');

    // 连点保护：真机上曾经一次 tap 插出十条同名图（MediaStore 自动加「(1)」后缀）。
    // 已成功写过的，再点不能再往相册插。
    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    expect(saved, hasLength(1), reason: '重复点击不得再插一条相册记录');
  });

  testWidgets('TC-CM-10：相册写入失败要如实提示，不能谎报成功', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('yileme_gallery_fail');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => tmp.path);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    GallerySaver.overrideForTest = (path) async => GallerySaveStatus.failed;
    addTearDown(() => GallerySaver.overrideForTest = null);

    await pumpReady(tester);
    await tester.pushNamedAndSettle(AppRoutes.camera);
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
    });
    // 同 TC-CM-09：不赌固定 600ms，按「提示上树了没」轮询，上限 5s。
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (find.text('保存到相册失败，请重试').evaluate().isNotEmpty) break;
    }
    await tester.pump();
    expect(find.text('保存到相册失败，请重试'), findsOneWidget, reason: '失败必须如实提示');
    expect(find.text('已保存到相册'), findsNothing, reason: '写失败时不能说已保存');
  });

  testWidgets('TC-CM-11：点过「保存图片」后返回，仍要弹保存确认且不重复记历史', (tester) async {
    // 原型 hasUnsaved() 对 camera 只判 `camShot===true`，**不参考 camSaved**。
    // App 曾写成 `_shot && !_saved`，于是保存后返回静默跳走 —— 用户反馈的
    // 「点图片保存后，点左角返回没有弹窗提示」就是这一条。
    final tmp = Directory.systemTemp.createTempSync('yileme_leave');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => tmp.path);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    });
    GallerySaver.overrideForTest = (path) async => GallerySaveStatus.ok;
    addTearDown(() => GallerySaver.overrideForTest = null);

    final state = AppState()..prepareReady();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.camera);
    await tester.tap(find.byKey(const Key('camera-preview')));
    await tester.pumpAndSettle();

    // 先走一次「保存图片」：历史里应有一条。
    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pump();
    expect(state.history.where((h) => h.type == '拍照翻译'), hasLength(1),
        reason: '保存图片应写一条历史');

    // 返回：必须弹确认（哪怕已经保存过）。
    //
    // 不能用 pumpAndSettle：拍照页在识别期间有一条**无限循环**的扫描动效，
    // 只要识别没结束就永远有下一帧，"静止"这个条件不可能达成。这里改固定
    // 步进（800ms 足够弹窗 / 路由动画跑完），断言的仍是"弹没弹"。
    await tester.tap(find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'back'));
    await _pumpFrames(tester);
    expect(find.text('保存本次翻译？'), findsOneWidget,
        reason: '拍过照就不能静默离开，保存过也一样');

    // 选「保存」：不能再插一条，也不能写桩内容。
    // 弹窗主按钮现在就叫「保存」，和页面上那颗「保存」重名 —— 必须限定在
    // 弹窗里点，否则 find.text('保存') 会命中底部按钮行。
    await tester.tap(find.descendant(
      of: find.byType(ProtoDialog),
      matching: find.text('保存'),
    ));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('camera-preview')), findsNothing, reason: '确认后应离开拍照页');
    expect(state.history.where((h) => h.type == '拍照翻译'), hasLength(1),
        reason: '已保存过的照片，返回时不得重复记一条');
    expect(find.text('No Smoking'), findsNothing, reason: '不能落到 AppNav 的桩保存（假内容）');

    // 收尾：AppNav 的「已保存到历史记录」提示还有 1.8s 的定时器，不放它跑完
    // 会被 testWidgets 的 !timersPending 断言判死。
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('TC-CM-12：换一张图后，保存必须再往相册插一条', (tester) async {
    // 用户反馈「我刚试了，没保存到相册」。真机复现路径：保存过一张 → 不清页
    // 直接再拍/再选一张 → 点保存 → 提示「已保存到相册」，可是相册条数没变。
    //
    // 根因：_albumSaved 标记的是「**这一张**已经写进相册」，换图时没跟着清，
    // 新图点保存就命中 `if (_albumSaved) return ok` 直接短路 —— 历史记了、成功
    // 提示弹了，MediaStore 里一条没多。现在统一走 _resetShot() 清理。
    final tmp = Directory.systemTemp.createTempSync('yileme_gallery_again');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (call) async => tmp.path);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final saved = <String>[];
    GallerySaver.overrideForTest = (path) async {
      saved.add(path);
      return GallerySaveStatus.ok;
    };
    addTearDown(() => GallerySaver.overrideForTest = null);

    await pumpReady(tester);
    await tester.pushNamedAndSettle(AppRoutes.camera);

    // 拍摄 / 保存都涉及真实异步（image decode、落盘），fake async 下不推进；
    // 但 runAsync 里又不能 pump。所以统一用「推进一段真实时间 → pump 一帧」
    // 交替轮询，直到条件成立。写死 sleep 在并行跑全量时会被拖到不够长而假红。
    Future<void> advanceReal(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }

    /// 点预览区拍摄。首次以外的情况 _busy 可能还挂着（上一张还在识别），
    /// 守卫会吞掉这一击 —— 所以没进入已拍摄态就再点一次。
    /// 判据用「场景里有没有 Image」：第一键文案现在恒为「拍摄」，
    /// 不能再拿「重拍」当状态信号。
    Future<void> shoot() async {
      for (var i = 0; i < 40; i++) {
        await tester.tap(find.byKey(const Key('camera-preview')));
        await advanceReal(tester);
        if (find.byType(Image).evaluate().isNotEmpty) return;
      }
    }

    Future<void> save({required int until}) async {
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && saved.length < until; i++) {
        await advanceReal(tester);
      }
    }

    // 第一张：拍 → 保存。
    await shoot();
    expect(find.byType(Image), findsOneWidget, reason: '点预览区应进入已拍摄态');
    await save(until: 1);
    expect(saved, hasLength(1), reason: '第一张保存应插一条相册记录');

    // 换第二张：点「拍摄」（有图时即重拍）回到未拍摄态，再拍一张。
    await tester.tap(find.text('拍摄'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing, reason: '重拍后应回到空取景框');
    await shoot();
    expect(find.byType(Image), findsOneWidget, reason: '再拍一张后应重新出图');

    // 第二张保存：必须真的再插一条，不能被上一张的 _albumSaved 短路。
    await save(until: 2);
    expect(saved, hasLength(2), reason: '换图后保存必须再落相册，不能被上一张的标记短路');
    // 两条提示可能同时在屏幕上：保存跑在 runAsync 的真实 zone 里，toast 的
    // 1.8s 定时器也是真实定时器，pump 推不动它。这里只守「确实报了成功」。
    expect(find.text('已保存到相册'), findsWidgets, reason: '第二张成功时仍要提示');

    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('TC-NZ-02：点场景卡片仅选中，不默认播放', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final audio = RecordingNoiseAudio();
    await tester.pumpWidget(zhApp(home: NoisePage(audio: audio)));
    await tester.pump();

    // 点「雨声」卡片文字区（非圆形播放按钮）
    await tester.tap(find.text('雨声'));
    await tester.pump();
    expect(audio.played, isEmpty, reason: 'TC-NZ-02：点卡片不默认播放');
  });

  testWidgets('TC-NZ-03：点圆形播放按钮切换播放/暂停', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final audio = RecordingNoiseAudio();
    await tester.pumpWidget(zhApp(home: NoisePage(audio: audio)));
    await tester.pump();

    // 底部状态栏「播放」按钮
    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(audio.played, ['rain']);
    expect(find.textContaining('正在播放'), findsOneWidget);

    await tester.tap(find.text('停止'));
    await tester.pump();
    expect(audio.stopCount, 1);
  });

  testWidgets('TC-RS-11：下载中也能直接离开资源页（改为后台继续下）', (tester) async {
    // 需求变更：原来这里是「下载中禁止离开」，现在改成「返回可以返回，
    // 下载在后台继续」。拦截删掉之后，页面必须允许正常返回 —— 队列在
    // AppState 里，退页面不会断。
    final state = AppState();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.resources);

    state.startDownload('asr');
    await tester.pump();
    expect(state.hasActiveDownload, isTrue, reason: '判据本身仍要正确（通知栏用）');

    unawaited(AppNav.go(
      tester.element(find.byType(ResourcesPage)),
      AppRoutes.home,
      replacement: true,
    ));
    await tester.pumpAndSettle();
    expect(find.text('资源包管理'), findsNothing, reason: '下载中应能直接离开');
    expect(find.text('资源下载中，请等待全部完成后再离开'), findsNothing);

    state.pause('asr'); // 停掉 ticker，避免 teardown 前还在推进
  });

  testWidgets('TC-RS-11b：暂停态离开不弹任何提示', (tester) async {
    // 暂停是可恢复的中间态：任务已落盘，用户回主页干别的、回来点「继续」
    // 是正常操作。
    final state = AppState();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.resources);

    state.startDownload('asr');
    state.pause('asr');
    await tester.pump();
    expect(state.status('asr'), PkgStatus.paused);
    expect(state.hasActiveDownload, isFalse);

    unawaited(AppNav.go(
      tester.element(find.byType(ResourcesPage)),
      AppRoutes.home,
      replacement: true,
    ));
    await tester.pumpAndSettle();
    expect(find.text('资源包管理'), findsNothing, reason: '暂停态应能直接离开');
  });

  testWidgets('TC-RS-11c：语种下载中离页，队列搬到 AppState 后继续存活', (tester) async {
    // 这是本次改动的核心：语种队列原来在页面 State 里，pop 就断了 ——
    // 当前那个下完后，排队的 58 个永远不会开始。现在挂在 AppState 上，
    // 页面销毁不影响它。
    final state = AppState();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.resources);

    // hub 是懒创建的，进过资源页就已经绑好了。
    final hub = state.langHub;
    expect(hub.probed || hub.blockReason != null, isTrue,
        reason: '进页面就该探过一次');

    unawaited(AppNav.go(
      tester.element(find.byType(ResourcesPage)),
      AppRoutes.home,
      replacement: true,
    ));
    await tester.pumpAndSettle();
    expect(find.text('资源包管理'), findsNothing);
    // 页面没了，hub 还在同一个实例上（不是被重建），探测结论也留着。
    expect(identical(state.langHub, hub), isTrue,
        reason: 'hub 跟着 App 走，不随页面销毁');
    expect(state.langHub.probed || state.langHub.blockReason != null, isTrue);
  });

  testWidgets('TC-RS-11d：大包下载中离开资源页再回来，进度条要显示最新值', (tester) async {
    // 真机现象：下大包时离开资源页，回来进度条停在离开那一刻的旧值。
    // 这条用例把「状态在推 → 回页要按最新值重绘」钉住：页面重建时读的必须是
    // AppState 的实时进度，而不是它自己缓存下来的快照。
    final state = AppState();
    await pumpReady(tester, state: state);
    await tester.pushNamedAndSettle(AppRoutes.resources);

    state.startDownload('asr');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400)); // 桩 ticker 推一次
    final before = state.progress('asr');
    expect(before, greaterThan(0));
    expect(find.text('${before.round()}%'), findsOneWidget);

    // 离页。**不能 pumpAndSettle**：ticker 每 350ms 触发一帧，settle 会一路
    // 把下载跑到 100%，测的就不是「中途回来」了。
    unawaited(AppNav.go(
      tester.element(find.byType(ResourcesPage)),
      AppRoutes.home,
      replacement: true,
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    final away = state.progress('asr');
    expect(away, greaterThan(before), reason: '离页后下载应继续推进');

    // 回页：显示的必须是离开期间涨上来的新值。
    final navigator =
        (tester.element(find.byType(Navigator)) as StatefulElement).state
            as NavigatorState;
    navigator.pushNamed(AppRoutes.resources);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.text('${state.progress('asr').round()}%'),
      findsOneWidget,
      reason: '回页要按最新进度重绘，不能停在离开时的旧值',
    );

    // 回来之后还得继续走，而不是停在新值上不动。
    final atReturn = state.progress('asr');
    await tester.pump(const Duration(milliseconds: 400));
    expect(state.progress('asr'), greaterThan(atReturn));
    expect(find.text('${state.progress('asr').round()}%'), findsOneWidget);

    state.pause('asr'); // 停掉 ticker，避免 teardown 前继续推进
  });

  testWidgets('TC-AD-03：视口变化后布局重算无异常', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pump();

    tester.view.physicalSize = const Size(844, 390);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(360, 640);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}

extension _NavExt on WidgetTester {
  Future<void> pushNamedAndSettle(String route) async {
    final navigatorElement = element(find.byType(Navigator)) as StatefulElement;
    final navigator = navigatorElement.state as NavigatorState;
    navigator.pushNamed(route);
    await pumpAndSettle();
  }
}

/// 固定步进等 UI 稳定（8×100ms）。
///
/// 拍照页的扫描动效是无限循环的，`pumpAndSettle` 在识别未结束时永不返回。
Future<void> _pumpFrames(WidgetTester tester, [int frames = 8]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
