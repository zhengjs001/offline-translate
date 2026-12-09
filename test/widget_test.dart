import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/text_utils.dart';
import 'package:offline_translate/features/noise/noise_audio.dart';
import 'package:offline_translate/features/noise/noise_page.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_icon.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';
import 'support/zh_app.dart';

/// 原型手机视口 390×844（screen-frame 370×824），测试按此尺寸。
Future<void> pumpPhone(WidgetTester tester, {AppState? state}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OfflineTranslateApp(skipConsent: true, state: state));
  await tester.pump();
}

void main() {
  testWidgets('app 启动 smoke：首页 1:1 元素可见', (tester) async {
    await pumpPhone(tester);

    // 一期默认未连接，首页设备卡走原型 #heroOff 态
    expect(find.text('添加设备'), findsOneWidget);
    expect(find.text('i96'), findsNothing);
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
    expect(title.overflow, isNull, reason: '标题永远不省略，宁可让型号让位');
    final model = tester.widget<Text>(find.text('Qwen3-ASR 0.6B'));
    // 型号改成可收缩：这一版放得下，省略号只是「型号太长时」的兜底。
    // 不加它的话，合包后的「Kokoro+Supertonic」会把 360dp 的整行撑破 37px。
    expect(model.overflow, TextOverflow.ellipsis);
    expect(model.maxLines, 1);
  });

  testWidgets('SecHeader：型号过长时自己省略，绝不撑破标题', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SecHeader(
            title: '语音合成 TTS',
            fixedTag: '固定引擎',
            model: 'Kokoro+Supertonic-With-A-Very-Long-Suffix',
          ),
        ),
      ),
    );

    // 溢出会被测试框架记成异常；这里主要验证「标题完整 + 不抛异常」。
    expect(tester.takeException(), isNull, reason: '长型号必须自己收窄，不能撑破整行');
    expect(find.text('语音合成 TTS'), findsOneWidget);
    expect(find.text('语音合成 ...'), findsNothing);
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

  testWidgets('三个一级页顶部不被状态栏 inset 二次加高（模拟 43px 状态栏）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 43);
    tester.view.viewPadding = const FakeViewPadding(top: 43);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
    await tester.pumpAndSettle();

    double topOf(String text) {
      final r = tester.renderObject<RenderParagraph>(find.text(text).first);
      return r.localToGlobal(Offset.zero).dy;
    }

    // 原型 .body.has-safe{padding-top:56} 的 56 是「屏幕顶 → 内容」的总距离。
    // 叠了状态栏 inset 后各页会整体多 43px；以下阈值均按无叠加的实测基准留出余量。
    expect(topOf('添加设备'), lessThan(120), reason: '首页 Hero 卡不得二次叠状态栏');

    await tester.tap(find.text('白噪音').last);
    await tester.pumpAndSettle();
    expect(topOf('雨声'), lessThan(175),
        reason: '白噪音卡片不得因 GridView 自动继承 MediaQuery.padding 而下移');

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    expect(topOf('外观'), lessThan(90), reason: '我的页列表不得二次叠状态栏');
  });

  testWidgets('首页 Tab 栏随系统底部导航自适应（模拟 34px 手势条）', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OfflineTranslateApp(skipConsent: true));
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
    // 1.7B 已删除：第三行及其按钮不应再出现。
    expect(find.byKey(const ValueKey('mt-lang-btn-2')), findsNothing);
    expect(find.text('Qwen3-1.7B'), findsNothing);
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

  testWidgets('清缓存：占用是真的，且点了有反应（不是死机）', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();

    // 占用已改成**真实测量**（`AppWipe.measureBytes`）：原来那个写死的
    // 24.8 MB 是假的，用户点「清除」看到数字掉到 0，其实一个字节都没删。
    // 测试宿主上 path_provider 通道不注册，测量会**永不回包**（不是抛异常），
    // 所以这条同时守住两件事：
    //   ① 页面上不再有编出来的假占用；
    //   ② 测量有 3s 兜底超时，点了「清理缓存」不会像死机一样毫无反应。
    expect(find.text('24.8 MB'), findsNothing, reason: '不该再有编出来的假占用');
    expect(find.text('0 MB'), findsOneWidget);

    await tester.tap(find.text('清理缓存').first);
    await tester.pump();
    // 推进 fake 时钟跨过 _measure 的兜底超时。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('清除'), findsOneWidget, reason: '确认弹窗必须真的弹出来');
    expect(find.text('取消'), findsOneWidget);

    // 取消掉，避免后续 fail 时留一个未完成的路由。
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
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

    // 原型 renderHistoryDetail 的 .detail-meta：
    //   来源取 t(HIST_TYPE_KEY[it.type])，句数用 it.count（纯数字），整体 flex 左对齐。
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? '')
        .toList();
    expect(texts, contains('文字翻译'), reason: '来源须显示被点记录的类型');
    expect(texts, contains('1'), reason: '句数须为纯数字（原型 it.count）');
    expect(texts.any((s) => s == '1 句'), isFalse, reason: '不得显示成「1 句」');
    expect(
      tester.getTopLeft(find.text('来源 ').first).dx,
      lessThan(30),
      reason: '元信息须贴左；Column 默认 crossAxisAlignment.center 会把 Wrap 居中',
    );
  });

  testWidgets('记录详情：同声听译按气泡渲染，语言对取自记录本身', (tester) async {
    final state = AppState()..prepareReady();
    state.addHistory(const HistoryEntry(
      type: '同声听译',
      summary: '同声听译 · 中文→English',
      meta: '3 句 · 09:05',
      src: '你现在在哪里？',
      mt: 'Where are you now?',
      key: 'listen-detail',
      srcLang: 'zh',
      tgtLang: 'en',
      lines: [
        HistoryLine(src: '你现在在哪里？', mt: 'Where are you now?'),
        HistoryLine(src: '我在楼下等你。', mt: 'I am waiting downstairs.'),
        HistoryLine(src: '好的，马上到。', mt: 'OK, be right there.'),
      ],
    ));
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('同声听译 · 中文→English').first);
    await tester.pumpAndSettle();

    // 原型 renderHistoryDetail()：type==='listen' 走 bub-wrap + bubbleHTML，
    // 一句一个 .bubble，不是两张 .detail-card。
    expect(find.byType(ChatBubble), findsNWidgets(3));
    expect(find.text('原文 · 中文'), findsNothing, reason: '听译记录不该退化成双卡');
    expect(find.text('我在楼下等你。'), findsOneWidget);
    // 语种胶囊来自记录自身（srcLang/tgtLang），不是当前页面的选择。
    expect(find.text('中文'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(find.text('09:05'), findsOneWidget);
    // 单向类型（同声听译）的语种栏保持单箭头，别被面对面的双向箭头带跑。
    expect(
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'arrowR'),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'swap'),
      findsNothing,
    );
  });

  testWidgets('记录详情：面对面按左右对话行渲染', (tester) async {
    final state = AppState()..prepareReady();
    state.addHistory(const HistoryEntry(
      type: '面对面',
      summary: '面对面 · 中文→English',
      meta: '2 句 · 10:12',
      src: '请问洗手间在哪里？',
      mt: 'Where is the restroom?',
      key: 'face-detail',
      srcLang: 'zh',
      tgtLang: 'en',
      lines: [
        HistoryLine(src: '请问洗手间在哪里？', mt: 'Where is the restroom?'),
        HistoryLine(src: 'The restroom is around the corner.', mt: '洗手间就在拐角处。', right: true),
      ],
    ));
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('历史记录').first);
    await tester.pumpAndSettle();
    // 面对面是双向对话：列表标题用双箭头，其余类型仍是单向箭头。
    expect(find.text('面对面 · 中文⇄English'), findsOneWidget);
    await tester.tap(find.text('面对面 · 中文⇄English').first);
    await tester.pumpAndSettle();

    expect(find.byType(ChatBubble), findsNothing, reason: '面对面走 .face-row，不是气泡');
    expect(find.text('请问洗手间在哪里？'), findsOneWidget);
    expect(find.text('洗手间就在拐角处。'), findsOneWidget);

    // 详情页语种栏同样用双箭头（原型是 swap 图标，不是 arrowR）。
    expect(
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'swap'),
      findsOneWidget,
      reason: '面对面详情要用双箭头',
    );
    expect(
      find.byWidgetPredicate((w) => w is ProtoIconWidget && w.name == 'arrowR'),
      findsNothing,
    );

    // 左右分侧：右侧说话人的气泡贴右，左侧的贴左（喇叭在气泡外侧）。
    // 不能比文本 dx —— 右侧那句原文长，气泡本身就接近满宽。
    Rect bubbleOf(String text) => tester.getRect(
          find.ancestor(of: find.text(text), matching: find.byType(Container)).first,
        );
    expect(bubbleOf('洗手间就在拐角处。').right, greaterThan(300), reason: '右侧气泡须贴右');
    expect(bubbleOf('请问洗手间在哪里？').left, lessThan(100), reason: '左侧气泡须贴左');

    // 回看场景整块可点：用户反馈喇叭小圆「不太容易点到」，气泡本身也要能点播报。
    expect(
      find.ancestor(
        of: find.text('洗手间就在拐角处。'),
        matching: find.byWidgetPredicate((w) => w is GestureDetector && w.onTap != null),
      ),
      findsWidgets,
      reason: '面对面行的气泡要挂播报手势，不必去瞄外侧的小圆',
    );
  });

  testWidgets('首页六宫格可导航到二级页', (tester) async {
    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    expect(find.text('输入要翻译的文字…'), findsOneWidget);
    expect(find.text('译文将显示在这里'), findsOneWidget);
  });

  testWidgets('未连外设时同传 / 面对面被拦下（设备门控归 App，不归 SDK）', (tester) async {
    // 这条规则属于译了么的产品：麦克风常开 + 外放，没戴耳机就会自听自答。
    // 但它**不在 SDK 里**——客户 App 可能根本没有外设端口，写死等于把两页变成
    // 永久不可达。SDK 只留一个默认 null 的钩子（`AppNav.accessGate`），由
    // `OfflineTranslateApp` 注入，所以这条用例测的是 App 层。
    await pumpPhone(tester);

    await tester.tap(find.text('同声听译').first);
    await tester.pumpAndSettle();

    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.text('请先连接蓝牙外设，完成配对后才能使用该功能。'), findsOneWidget);
    // 没有跳转：首页还在前台（被 push 覆盖的页会 offstage，find 找不到）
    expect(find.text('添加设备'), findsOneWidget, reason: '被拦下时不该离开首页');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // 面对面同样被拦
    await tester.tap(find.text('面对面').first);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.text('添加设备'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('连上设备后同传放行（门控只判连接状态）', (tester) async {
    // prepareReady = 已连接 + 必装包就绪，两道门控都过
    final state = AppState()..prepareReady();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('同声听译').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('设备未连接'), findsNothing);
    expect(find.text('添加设备'), findsNothing, reason: '已经离开首页，进到听译页');
  });

  testWidgets('W8 门控：文字翻译按引擎自检放行，不再被「资源未下载」拦截', (tester) async {
    await pumpPhone(tester);

    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    // 文字翻译依赖的是翻译引擎，不是 asr/tts 包；硬按「全部包 done」卡门控，
    // 会让无 GMS 机型永远进不去（也永远看不到引擎降级提示）。
    expect(find.text('离线资源未下载'), findsNothing);
    expect(find.byType(TextField), findsOneWidget, reason: '应直接进入文字翻译页');

    // 冲掉可能残留的 toast 定时器
    await tester.pump(const Duration(milliseconds: 2000));
  });

  testWidgets('W8 门控：听译仍按资源包拦截（asr + tts 未下载）', (tester) async {
    // 只连设备、不 prepareReady：包保持 idle，才测得到资源门控
    final state = AppState()..connectDevice();
    await pumpPhone(tester, state: state);

    await tester.tap(find.text('同声听译').first);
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
    expect(AppStrings(const Locale('zh')).t('appName'), '译了么');
    expect(AppStrings(const Locale('en')).t('appName'), 'Yileme');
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
    await tester.pumpWidget(zhApp(home: NoisePage(audio: audio)));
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

    await tester.pumpWidget(zhApp(home: NoisePage(audio: RecordingNoiseAudio())));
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
    await tester.pumpWidget(zhApp(home: NoisePage(audio: audio)));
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
    await tester.pumpWidget(zhApp(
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

  testWidgets('文字翻译：切换「翻译中…」时按钮不变宽，清空不被挤走', (tester) async {
    await pumpPhone(tester);
    await tester.tap(find.text('文字翻译').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '你好');
    await tester.pump();

    // 按钮靠右对齐：主按钮一变宽，「清空」就被推着左移，真机上整行在抖。
    final clearBefore = tester.getTopLeft(find.text('清空'));
    await tester.tap(find.text('翻译'));
    await tester.pump(); // 只走一帧：此时已进 busy，翻译还没返回

    expect(find.text('翻译中…'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('清空')),
      clearBefore,
      reason: '主按钮切文案后宽度必须不变（两种文案都参与定宽）',
    );

    // 冲掉翻译失败后的 toast 定时器
    await tester.pump(const Duration(seconds: 2));
  });
}
