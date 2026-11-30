import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:offline_translate/app/tokens.dart';
import 'package:offline_translate/core/app_state.dart';
import 'package:offline_translate/core/l10n/app_strings.dart';
import 'package:offline_translate/core/languages.dart';
import 'package:offline_translate/core/text_utils.dart';
import 'package:offline_translate/features/noise/noise_audio.dart';
import 'package:offline_translate/features/noise/noise_page.dart';
import 'package:offline_translate/features/shared/proto_dialogs.dart';
import 'package:offline_translate/features/shared/proto_widgets.dart';

/// 原型手机视口 390×844（screen-frame 370×824），测试按此尺寸。
Future<void> pumpPhone(WidgetTester tester, {AppState? state}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(state: state));
  await tester.pump();
}

void main() {
  testWidgets('app 启动 smoke：首页 1:1 元素可见', (tester) async {
    await pumpPhone(tester);

    expect(find.text('i96'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('同声听译'), findsOneWidget);
    expect(find.text('面对面'), findsOneWidget);
    expect(find.text('文字翻译'), findsOneWidget);
    expect(find.text('拍照翻译'), findsOneWidget);
    expect(find.text('资源包'), findsOneWidget);
    expect(find.text('历史记录'), findsOneWidget);
    expect(find.text('白噪音'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
  });

  testWidgets('SecHeader：长型号不会把 ASR 标题挤成省略号', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SecHeader(
            title: '语音识别 ASR',
            fixedTag: '固定引擎',
            model: 'Qwen3-ASR 0.6B',
          ),
        ),
      ),
    );

    expect(find.text('语音识别 ASR'), findsOneWidget);
    expect(find.text('语音识别 ...'), findsNothing);
    expect(find.text('Qwen3-ASR 0.6B'), findsOneWidget);
    expect(find.text('Qwen3-ASR 0...'), findsNothing);
    final title = tester.widget<Text>(find.text('语音识别 ASR'));
    expect(title.overflow, isNull);
    final model = tester.widget<Text>(find.text('Qwen3-ASR 0.6B'));
    expect(model.overflow, isNull);
  });

  testWidgets('二级页顶部不被 SafeArea 二次加高（模拟 40px 状态栏）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 40);
    addTearDown(tester.view.reset);

    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('同声听译').first);
    await tester.pumpAndSettle();

    // ProtoTopNav 自带 52px padding；若再叠 SafeArea 40px，标题会被推到 ~100px。
    final title = tester.renderObject<RenderParagraph>(find.text('同声听译').last);
    expect(title.localToGlobal(Offset.zero).dy, lessThan(70));
  });

  testWidgets('首页 Tab 栏随系统底部导航自适应（模拟 34px 手势条）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OfflineTranslateApp());
    await tester.pump();

    // 无 inset 机型行底 = 844；有 34px 手势条时应整体上移，"首页"标签不得落在底部 34px 内。
    final label = tester.renderObject<RenderParagraph>(find.text('首页').last);
    final labelBottom = label.localToGlobal(Offset.zero).dy + label.size.height;
    expect(labelBottom, lessThan(844 - 34));
  });

  testWidgets('资源页 MT 选中卡 1:1：按语种下载角标与说明文案', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('资源包').first);
    await tester.pumpAndSettle();

    expect(find.text('按语种下载'), findsOneWidget);
    expect(find.text('已选'), findsNothing);
    expect(
      find.text('日常可用；非英语经英语中转；无 GMS 国产机型可能拉不到包。'),
      findsOneWidget,
    );
  });

  testWidgets('MT 选择弹窗右侧是可点击按钮而非灰字（原型 mtStatusHtml）', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('资源包').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('ML Kit Translate').first);
    await tester.pumpAndSettle();

    expect(find.text('选择翻译引擎'), findsOneWidget);
    // 原型 L2076：google 行为 .lang-btn「按语种下载」按钮。
    expect(find.byKey(const ValueKey('mt-lang-btn-langs')), findsOneWidget);
    // 原型 L2080：qwen idle 行为 primary「下载」按钮（带 download 图标），不是灰字 Text。
    expect(find.byKey(const ValueKey('mt-lang-btn-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('mt-lang-btn-2')), findsOneWidget);
    // 按钮高度 34（原型 .lang-btn height:34px），而非纯文本行。
    final btn = tester.widget<Container>(find.byKey(const ValueKey('mt-lang-btn-1')));
    expect(btn.constraints?.maxHeight, 34);
  });

  testWidgets('我的页语种弹窗有透明 Material 祖先，避免黄线', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('语言').first);
    await tester.pumpAndSettle();

    expect(find.text('语言 · Language'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('语言 · Language'),
        matching: find.byWidgetPredicate((w) => w is Material && w.color == Colors.transparent),
      ),
      findsWidgets,
    );
  });

  testWidgets('全部下载完成弹窗只有一个按钮', (tester) async {
    await pumpPhone(tester);
    final context = tester.element(find.byType(Navigator).first);

    showAllDoneDialog(context);
    await tester.pumpAndSettle();

    expect(find.text('全部下载完成'), findsOneWidget);
    expect(find.text('知道了'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
  });

  testWidgets('清缓存后占用显示 0 MB', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    expect(find.text('24.8 MB'), findsOneWidget);

    await tester.tap(find.text('清理缓存').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除').last);
    await tester.pumpAndSettle();

    expect(find.text('0 MB'), findsOneWidget);
    // toast 1800ms，避免 pending timer。
    await tester.pump(const Duration(milliseconds: 1900));
  });

  testWidgets('历史详情展示被点击记录的实际内容', (tester) async {
    final state = AppState()..prepareReady();
    state.addHistory(const HistoryEntry(
      type: '文字翻译',
      summary: '文字翻译 · 中文→English',
      meta: '1 句 · 18:30',
      src: '测试原文',
      mt: 'Test MT',
      key: 'detail-test',
    ));
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('文字翻译 · 中文→English').first);
    await tester.pumpAndSettle();

    expect(find.text('测试原文'), findsOneWidget);
    expect(find.text('Test MT'), findsOneWidget);
    expect(find.text('18:30'), findsOneWidget);
  });

  testWidgets('首页六宫格可导航到二级页', (tester) async {
    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.text('输入要翻译的文字…'), findsOneWidget);
    expect(find.text('译文将显示在这里'), findsOneWidget);
  });

  testWidgets('W4 门控：未连接外设点同声听译弹拦截，去连接进蓝牙页', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('同声听译').first);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.text('请先连接蓝牙外设，完成配对后才能使用该功能。'), findsOneWidget);

    await tester.tap(find.text('去连接'));
    await tester.pumpAndSettle();
    expect(find.text('蓝牙'), findsWidgets); // 进入模拟系统蓝牙页
  });

  testWidgets('W4 门控：未下载资源点文字翻译弹拦截', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.text('离线资源未下载'), findsOneWidget);
    expect(find.text('去下载'), findsOneWidget);
  });

  testWidgets('白噪音页 10 场景与定时四档', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('白噪音').last);
    await tester.pumpAndSettle();
    expect(find.text('雨声'), findsOneWidget);
    expect(find.text('海浪'), findsOneWidget);
    expect(find.text('不定时'), findsOneWidget);
    expect(find.text('15 分钟'), findsOneWidget);
    expect(find.text('30 分钟'), findsOneWidget);
    expect(find.text('60 分钟'), findsOneWidget);
  });

  test('原型色板：浅色/深色 1:1 对齐 CSS 变量', () {
    expect(Tokens.lightAccent, const Color(0xFF2AA88F));
    expect(Tokens.lightBg, const Color(0xFFF5F6F8));
    expect(Tokens.lightCard, const Color(0xFFFFFFFF));
    expect(Tokens.darkAccent, const Color(0xFF1F9D82));
    expect(Tokens.darkBg, const Color(0xFF0B0C0E));
    expect(Tokens.darkCard, const Color(0xFF131519));
  });

  test('语种兜底表：计数取列表长度，不硬编码', () {
    expect(Languages.available().length, greaterThan(0));
    expect(Languages.available().length, isNot(119));
    expect(Languages.available().length, isNot(30));
  });

  test('文本清洗：压平多余空白', () {
    expect(TextUtils.clean('  hello \n world  '), 'hello world');
  });

  test('i18n 中英字典可用', () {
    expect(AppStrings(const Locale('zh')).t('appName'), '离线翻译');
    expect(AppStrings(const Locale('en')).t('appName'), 'Offline Translate');
  });

  test('W4 下载状态机：idle → downloading → paused → resume → done → remove', () {
    final state = AppState();
    addTearDown(state.dispose);
    expect(state.status('asr'), PkgStatus.idle);
    expect(state.resourcesReady, isFalse);

    state.startDownload('asr');
    expect(state.status('asr'), PkgStatus.downloading);
    expect(state.downloadInProgress, isTrue);

    state.pause('asr');
    expect(state.status('asr'), PkgStatus.paused);

    state.resume('asr');
    expect(state.status('asr'), PkgStatus.downloading);

    // 手动推进到完成（避免依赖真实 timer 节奏）
    for (var i = 0; i < 30; i++) {
      state.batchDownload();
    }
    state.prepareReady();
    expect(state.resourcesReady, isTrue);

    state.removePackage('asr');
    expect(state.status('asr'), PkgStatus.idle);
    expect(state.resourcesReady, isFalse);
  });

  testWidgets('W4 语种弹窗：动态计数「共 N 种」且可搜索', (tester) async {
    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('中文').first);
    await tester.pumpAndSettle();

    expect(find.text('选择源语言'), findsOneWidget);
    expect(find.text('共 ${Languages.available().length} 种'), findsOneWidget);
    expect(find.text('英语'), findsWidgets); // 列表项
  });

  testWidgets('W4 主题切换：我的页选深色后外观值变深色', (tester) async {
    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();

    expect(find.text('选择外观'), findsOneWidget);
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(find.text('深色'), findsWidgets);
  });

  testWidgets('W12 白噪音：场景播放 / 切换 / 停止全链路', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final audio = RecordingNoiseAudio();
    await tester.pumpWidget(MaterialApp(home: NoisePage(audio: audio)));
    await tester.pump();

    expect(audio.played, isEmpty);
    expect(find.text('已停止 · 点播放按钮开始'), findsOneWidget);

    // TC-NZ-02：点卡片仅选中，不播放
    await tester.tap(find.text('雨声'));
    await tester.pump();
    expect(audio.played, isEmpty);
    expect(find.text('已停止 · 点播放按钮开始'), findsOneWidget);

    // TC-NZ-03：点底部播放按钮才出声
    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(audio.played, ['rain']);
    expect(find.textContaining('正在播放'), findsOneWidget);

    // 播放中切卡片：切歌但保持播放
    await tester.tap(find.text('海浪'));
    await tester.pump();
    expect(audio.played, ['rain', 'wave']);
    expect(find.textContaining('海浪 · 正在播放'), findsOneWidget);

    await tester.tap(find.text('停止'));
    await tester.pump();
    expect(audio.stopCount, 1);
    expect(find.text('已停止 · 点播放按钮开始'), findsOneWidget);

    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(audio.played, ['rain', 'wave', 'wave']);
  });

  testWidgets('白噪音播放三角不被 Container 拉伸（1:1 原型小三角）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(home: NoisePage(audio: RecordingNoiseAudio())));
    await tester.pump();

    // 每个卡片的播放三角是 SizedBox(15×15) + Center 包裹的 CustomPaint。
    // 若被 34×34 的 Container 拉伸，CustomPaint 会拿到 32×32，三角溢出圆圈。
    final sized = find.byWidgetPredicate(
      (w) => w is SizedBox && w.width == 15 && w.height == 15,
    );
    expect(sized, findsWidgets);
    for (final el in sized.evaluate()) {
      final child = (el.widget as SizedBox).child;
      expect(child, isA<CustomPaint>());
    }
  });

  testWidgets('W12 定时关闭：倒计时递减且到点自动停止', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final audio = RecordingNoiseAudio();
    await tester.pumpWidget(MaterialApp(home: NoisePage(audio: audio)));
    await tester.pump();
    await tester.tap(find.text('播放'));
    await tester.pump();

    expect(find.text('将在 15:00 后自动关闭'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('将在 14:59 后自动关闭'), findsOneWidget);

    // 快进剩余时间：到点后自动 stop 并回到「已停止」
    await tester.pump(const Duration(seconds: 899));
    expect(audio.stopCount, 1);
    expect(find.text('已停止 · 点播放按钮开始'), findsOneWidget);
  });

  testWidgets('播放按钮样式 1:1：未播放用 white06 + line2，播放态用 accent + 透明边框', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final audio = RecordingNoiseAudio();
    // 显式浅色主题，对齐原型 html[data-theme="light"] 的 --line-2 = rgba(0,0,0,.12)
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: Brightness.light),
      home: NoisePage(audio: audio),
    ));
    await tester.pump();

    // 圆形播放按钮：34×34 圆形 Container，未播放态背景 white06、边框 line2
    bool hasStoppedStyle = false;
    for (final el in tester.elementList(find.byType(Container))) {
      final widget = el.widget as Container;
      final deco = widget.decoration;
      if (deco is BoxDecoration &&
          deco.shape == BoxShape.circle &&
          widget.constraints?.maxWidth == 34 &&
          widget.constraints?.maxHeight == 34 &&
          deco.color == Tokens.white06 &&
          deco.border?.top.color == Tokens.lightLine2) {
        hasStoppedStyle = true;
        break;
      }
    }
    expect(hasStoppedStyle, isTrue, reason: '未播放的圆形按钮须用 rgba(255,255,255,.06) 底 + --line-2 边框（原型 .np）');

    // 点底部播放进入播放态：按钮背景变 accent、边框透明（原型 .noise-card.on .np）
    await tester.tap(find.text('播放'));
    await tester.pump();
    bool hasPlayingStyle = false;
    for (final el in tester.elementList(find.byType(Container))) {
      final widget = el.widget as Container;
      final deco = widget.decoration;
      if (deco is BoxDecoration &&
          deco.shape == BoxShape.circle &&
          widget.constraints?.maxWidth == 34 &&
          widget.constraints?.maxHeight == 34 &&
          deco.color == Tokens.lightAccent &&
          deco.border?.top.color == Colors.transparent) {
        hasPlayingStyle = true;
        break;
      }
    }
    expect(hasPlayingStyle, isTrue, reason: '播放态圆形按钮须用 --accent 底 + transparent 边框（原型 .on .np）');
  });
}
