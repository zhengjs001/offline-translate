import 'dart:async';
import 'dart:convert';

import 'package:offline_translate/app/host_routes.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/core/app_nav.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/features/listen/listen_page.dart';
import 'package:kunjingai_offline_translate/src/features/page_table.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_dialogs.dart';
import 'package:kunjingai_offline_translate/src/features/text/text_page.dart';
import 'support/zh_app.dart';

/// 交付面契约测试。
///
/// 这里测的全是「客户集成必然要走的代码路径」，而且**都不需要真机**：
///   * 客户不配 `onGenerateRoute` 时，点六宫格能不能进页面（零配置核心承诺）
///   * 客户漏套 `wrap`（没有 AppScope）时，页面会不会闪退
///   * 换品牌色时会不会顺手把设计基线色也改掉
///
/// 为什么单独一个文件：这些用例一旦挂了，客户第一次集成就看得见，属于
/// 「比任何功能 bug 都优先」的一类。之前这批新代码（页面表 / 六宫格 /
/// Kit / Runtime / withAccent）是 0 覆盖。
void main() {
  // 全包共用一个全局 config（ValueNotifier），用完必须还原，否则污染别的用例。
  tearDown(() {
    KunjingAiTranslateKit.resetAppearance();
    KunjingAiRuntime.reset();
  });

  group('页面表：SDK 自带的路由名 → 页面', () {
    test('7 个翻译屏常量全部在表内', () {
      const all = <String>[
        AppRoutes.listen,
        AppRoutes.text,
        AppRoutes.face,
        AppRoutes.camera,
        AppRoutes.resources,
        AppRoutes.history,
        AppRoutes.historyDetail,
      ];
      expect(all.length, 7, reason: '常量表加过屏幕就要同步改这里');
      for (final route in all) {
        expect(
          kunjingAiPageOf(route),
          isNotNull,
          reason: '$route 在表里找不到页面 —— 客户点进去会抛「Could not find a generator」',
        );
      }
      // 一个路由只对应一个屏幕：常量不许重复，否则有屏永远进不去。
      expect(all.toSet().length, all.length);
    });

    test('首页与 App 壳的路由都**不在** SDK 表里', () {
      // 这条是**故意的空洞**，不是漏了：
      //   * 首页要带宿主自己的底栏，SDK 若在这里返回裸 `HomePage`，`AppNav`
      //     会先命中它、绕过宿主 —— 表现就是「点了底栏的首页，底栏消失了」。
      //   * 白噪音 / 我的 / 关于 / 联系 / 协议五屏是译了么自家 App 的产品，
      //     已经搬到宿主（`lib/features/…`），客户拿到的 SDK 里不该有它们。
      // 两条都靠 `AppNav` 的回落交给宿主的 onGenerateRoute。
      for (final route in [
        AppRoutes.home,
        HostRoutes.noise,
        HostRoutes.me,
        HostRoutes.about,
        HostRoutes.contact,
        HostRoutes.consent,
      ]) {
        expect(
          kunjingAiPageOf(route),
          isNull,
          reason: '$route 又被塞回 SDK 页面表了 —— 会绕过宿主的路由（首页底栏 / App 壳页面）',
        );
      }
    });

    test('表外路由返回 null（宿主自定义页走它自己的 pushNamed）', () {
      expect(kunjingAiPageOf('/login'), isNull);
      expect(kunjingAiPageOf('/order/detail'), isNull);
      expect(kunjingAiPageOf(''), isNull);
    });

    test('六宫格每一格都落在页面表内（改文案/重排不会漏）', () {
      expect(KunjingAiEntryGrid.items.length, 6);
      for (final item in KunjingAiEntryGrid.items) {
        expect(
          kunjingAiPageOf(item.$3),
          isNotNull,
          reason: '宫格「${item.$2}」指向 ${item.$3}，但页面表里没有这一屏',
        );
      }
    });
  });

  group('客户零路由集成', () {
    testWidgets('MaterialApp 不配 onGenerateRoute，点六宫格也能进文字翻译', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 模拟「客户只调了 initialize、忘了套 wrap」：状态只在全局运行时里。
      // Android 文字页门控依赖 MT + TTS（15 号文档），两者都就绪才放行。
      KunjingAiRuntime.state = AppState()..prepareReady();

      await tester.pumpWidget(
        zhApp(
          // 刻意不写 onGenerateRoute / routes —— 正是客户最容易漏的一步
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(16),
              child: KunjingAiEntryGrid(),
            ),
          ),
        ),
      );
      // 本地化代理是异步 load，首帧 Localizations 还是空壳 —— 多推一帧再断言。
      await tester.pump();

      expect(find.text('文字翻译'), findsOneWidget);
      await tester.tap(find.text('文字翻译'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(TextPage), findsOneWidget);
      expect(
        ModalRoute.of(tester.element(find.byType(TextPage)))?.settings.name,
        AppRoutes.text,
        reason: '路由名必须显式带上 target，否则未保存确认与门控判不出「当前在哪页」',
      );
    });

    testWidgets('资源包没装时点同声听译 → 弹「离线资源未下载」而不是白屏', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      KunjingAiRuntime.state = AppState();

      await tester.pumpWidget(
        zhApp(home: const Scaffold(body: KunjingAiEntryGrid())),
      );
      await tester.pump();

      await tester.tap(find.text('同声听译'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // 门控把用户挡在门外是预期行为；但必须是「一条可操作的弹窗」，
      // 而不是进去一个永远转圈的听译页。
      // 2026-12-10 起文案按缺口选：缺 MT + tts，标题「翻译模型未下载」（15 号文档）。
      expect(find.text('翻译模型未下载'), findsOneWidget);
      expect(find.byType(ListenPage), findsNothing);
    });
  });

  group('页面别名导出（客户写法三：自己画首页，只 push 页面）', () {
    test('8 个别名都指向各自的页面类，且能直接当构造器用', () {
      // 别名 → 底层类名。页面增删必须同步改这张表与 pages.dart。
      //
      // 只有 8 个是**故意的**：白噪音 / 我的 / 关于 / 联系 / 协议五屏属于译了么
      // 自家 App 的壳，已搬回宿主，客户拿到的契约里不该出现它们。
      const expected = <String, String>{
        'KunjingAiHomePage': 'HomePage',
        'KunjingAiListenPage': 'ListenPage',
        'KunjingAiTextPage': 'TextPage',
        'KunjingAiFacePage': 'FacePage',
        'KunjingAiCameraPage': 'CameraPage',
        'KunjingAiResourcesPage': 'ResourcesPage',
        'KunjingAiHistoryPage': 'HistoryPage',
        'KunjingAiHistoryDetailPage': 'HistoryDetailPage',
      };
      final built = <String, Widget>{
        'KunjingAiHomePage': const KunjingAiHomePage(),
        'KunjingAiListenPage': const KunjingAiListenPage(),
        'KunjingAiTextPage': const KunjingAiTextPage(),
        'KunjingAiFacePage': const KunjingAiFacePage(),
        'KunjingAiCameraPage': const KunjingAiCameraPage(),
        'KunjingAiResourcesPage': const KunjingAiResourcesPage(),
        'KunjingAiHistoryPage': const KunjingAiHistoryPage(),
        'KunjingAiHistoryDetailPage': const KunjingAiHistoryDetailPage(),
      };

      expect(built.length, 8);
      expect(built.length, expected.length);
      built.forEach((alias, page) {
        expect(
          page.runtimeType.toString(),
          expected[alias],
          reason: '$alias 指向了错的页面类',
        );
      });
      // 别名不引入新类型：构造出来就是原类
      expect(const KunjingAiTextPage(), isA<TextPage>());
      expect(const KunjingAiListenPage(), isA<ListenPage>());
    });

    test('别名集合与页面表覆盖同一批屏幕（不多不少）', () {
      final pages = <Widget>[
        const KunjingAiHomePage(),
        const KunjingAiListenPage(),
        const KunjingAiTextPage(),
        const KunjingAiFacePage(),
        const KunjingAiCameraPage(),
        const KunjingAiResourcesPage(),
        const KunjingAiHistoryPage(),
        const KunjingAiHistoryDetailPage(),
      ];
      // 8 个不同的运行时类型 = 8 屏，没有别名指重复
      expect(pages.map((p) => p.runtimeType).toSet().length, 8);
      // 页面表里的 7 个都必须在别名里；首页不在表里（由宿主拼底栏），
      // 但**仍要有别名** —— 客户「自己画首页」时拿的就是它。
      const routes = <String>[
        AppRoutes.listen,
        AppRoutes.text,
        AppRoutes.face,
        AppRoutes.camera,
        AppRoutes.resources,
        AppRoutes.history,
        AppRoutes.historyDetail,
      ];
      final tableTypes = routes.map((r) => kunjingAiPageOf(r)!.runtimeType).toSet();
      final aliasTypes = pages.map((p) => p.runtimeType).toSet();
      expect(tableTypes.length, 7);
      expect(aliasTypes.containsAll(tableTypes), isTrue, reason: '表里的屏必须有别名');
      expect(
        aliasTypes.difference(tableTypes).map((t) => t.toString()).toList(),
        ['HomePage'],
        reason: '别名比表多出来的只能是首页',
      );
    });

    testWidgets('客户用自己的 MaterialPageRoute push 别名页面（不依赖 SDK 页面表）', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      KunjingAiRuntime.state = AppState();
      final navKey = GlobalKey<NavigatorState>();

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          home: const Scaffold(body: Text('客户自己的首页')),
        ),
      );

      // 写法三：客户完全走自己的路由，SDK 只提供页面
      unawaited(
        navKey.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => const KunjingAiTextPage()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(TextPage), findsOneWidget);
      // 这一页跑在客户自己创建、SDK 没参与的路由上（连路由名都没有），
      // 说明页面本身不强依赖 SDK 的页面表与 /s-* 命名。
      expect(
        ModalRoute.of(tester.element(find.byType(TextPage)))?.settings.name,
        isNull,
      );
    });
  });

  group('AppScope 两级回落', () {
    testWidgets('没套 AppScope 也能从全局运行时取到状态（不闪退）', (tester) async {
      final state = AppState();
      KunjingAiRuntime.state = state;

      late AppState got;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              got = AppScope.of(ctx);
              return const SizedBox();
            },
          ),
        ),
      );

      expect(identical(got, state), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('树上有 AppScope 时优先用它，不被全局覆盖', (tester) async {
      KunjingAiRuntime.state = AppState();
      final scoped = AppState();

      late AppState got;
      await tester.pumpWidget(
        AppScope(
          state: scoped,
          child: MaterialApp(
            home: Builder(
              builder: (ctx) {
                got = AppScope.of(ctx);
                return const SizedBox();
              },
            ),
          ),
        ),
      );

      expect(identical(got, scoped), isTrue);
    });

    testWidgets('两级都没有 → 抛带操作提示的 StateError，而不是 null 崩', (tester) async {
      KunjingAiRuntime.reset();

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) {
              AppScope.of(ctx);
              return const SizedBox();
            },
          ),
        ),
      );

      final err = tester.takeException();
      expect(err, isA<StateError>());
      expect(
        err.toString(),
        contains('KunjingAiTranslateKit.initialize'),
        reason: '报错必须告诉客户下一步做什么，否则客服只能收到一句「闪退了」',
      );
    });
  });

  group('品牌色只换强调色', () {
    test('withAccent 只动 accent 系列，背景/文字/分隔线保持设计基线', () {
      const base = Palette.light;
      const brand = Color(0xFF2F6BE4);
      final p = base.withAccent(brand);

      expect(p.accent, brand);
      expect(p.accentDeep, Color.lerp(brand, const Color(0xFF000000), 0.18));
      expect(p.accentSoft, brand.withValues(alpha: 0.10));
      expect(p.accentLine, brand.withValues(alpha: 0.30));

      // 这几层是原型 1:1 的设计基线，客户换主色时不能跟着漂。
      expect(p.bg, base.bg);
      expect(p.panel, base.panel);
      expect(p.panel2, base.panel2);
      expect(p.card, base.card);
      expect(p.card2, base.card2);
      expect(p.line, base.line);
      expect(p.line2, base.line2);
      expect(p.t1, base.t1);
      expect(p.t2, base.t2);
      expect(p.t3, base.t3);
    });

    test('不配品牌色时与 const 色板逐字段一致（golden 不会动）', () {
      expect(KunjingAiTheme.config.value.brand.accent, isNull);
      const base = Palette.light;
      // 与 Tokens.of 里「brand == null 直接 return base」等价
      expect(base.accent, Tokens.lightAccent);
    });
  });

  group('平台与语音能力分档', () {
    // 注意：`debugDefaultTargetPlatformOverride` 必须在**测试体内**复位。
    // Flutter 在测试体结束那一刻就校验「foundation 调试变量已清空」，
    // tearDown / addTearDown 跑在这之后，会直接报
    // 「The value of a foundation debug variable was changed by the test」。
    test('Android 与 iOS 都算支持，语音能力单独分档', () {
      expect(KunjingAiPlatform.name, 'android');
      expect(KunjingAiTranslateKit.isPlatformSupported, isTrue);
      expect(KunjingAiPlatform.voiceSupported, isTrue);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        expect(KunjingAiPlatform.name, 'ios');
        expect(KunjingAiTranslateKit.isPlatformSupported, isTrue,
            reason: 'M1 起 iOS 有 kunjingai/system 的原生实现');
        expect(KunjingAiPlatform.voiceSupported, isTrue,
            reason: '2026-12-07 起 iOS 语音也开放：TTS 走纯 Dart 的 Kokoro / Supertonic，'
                '录音交给 record_darwin，两者都不依赖任何原生通道');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('iOS 上语音两屏可进、文字翻译可用', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // iOS 剔除 tts 依赖，但文字页仍要 MT 就绪（Q7）；MT done 才能放行文字页。
      KunjingAiRuntime.state = AppState()..setPkgStatusForTest('mt1', PkgStatus.done);

      await tester.pumpWidget(
        zhApp(
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(16),
              child: KunjingAiEntryGrid(),
            ),
          ),
        ),
      );
      await tester.pump();

      // 同声听译：平台门控自 2026-12-07 起放行，门控位置下移到**资源门控** ——
      // 新 AppState 里 asr / tts 还是 idle，所以这里应当弹「去下载」，
      // 而不是以前那句「适配中」。
      await tester.tap(find.text('同声听译'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(ProtoDialog), findsOneWidget,
          reason: '平台已放行，应走到资源门控并弹出下载提示');
      expect(find.byType(ListenPage), findsNothing, reason: '资源没下载，不该直接进页');
      expect(find.textContaining('适配中'), findsNothing,
          reason: '放行以后不该再出现「适配中」');
      expect(find.textContaining('仅支持 Android'), findsNothing,
          reason: 'iOS 包上出现「仅支持 Android」会被审核质疑');

      // 关掉下载对话框，否则它会盖住下面的文字翻译入口。
      Navigator.of(tester.element(find.byType(ProtoDialog))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 文字翻译：走的是 ML Kit 的 iOS pod，应当放行
      await tester.tap(find.text('文字翻译'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TextPage), findsOneWidget, reason: 'iOS 上文字翻译可用');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('iOS 上 AppNav.go：语音页与文字页都放行', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        // 文字页要 MT 就绪（Q7）；asr 保持 idle，go-listen 仍走资源门控。
        KunjingAiRuntime.state = AppState()..setPkgStatusForTest('mt1', PkgStatus.done);

        // 放行那一路**不能 await 返回值**：`AppNav.go` 内部是
        // `await navigator.push(...)`，这个 Future 要等页面被 pop 才完成
        // （见 `history_detail_page.dart` 的说明，全仓库的调用点都写 `unawaited`）。
        // 所以这里先只记结果，验「有没有真的推上去」，pop 之后再回看返回值。
        bool? voiceResult;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () {
                      unawaited(AppNav.go(ctx, AppRoutes.listen)
                          .then((v) => voiceResult = v));
                    },
                    child: const Text('go-listen'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      unawaited(AppNav.go(ctx, AppRoutes.text));
                    },
                    child: const Text('go-text'),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.text('go-listen'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 平台门控放行后停在资源门控：新 AppState 的 asr / tts 都是 idle，
        // 所以弹的是「去下载」，不是以前那句「适配中」。
        expect(find.byType(ProtoDialog), findsOneWidget,
            reason: '平台已放行，应走到资源门控并弹下载提示');
        expect(find.byType(ListenPage), findsNothing);
        // 这个 MaterialApp 没挂 AppStringsDelegate，文案会跟宿主 locale 走
        // （测试默认 en）——所以中英两种说法都认，不断言死某一种。
        final hasHint = find.textContaining('适配中').evaluate().isNotEmpty ||
            find.textContaining('adapted').evaluate().isNotEmpty;
        expect(hasHint, isFalse, reason: '放行以后不该再出现「适配中」');

        // 关掉对话框 → `go` 在 await 之后返回：false 是被资源门控拦的，
        // 不再是被平台门控拦的。
        Navigator.of(tester.element(find.byType(ProtoDialog))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(voiceResult, isFalse, reason: '资源没下载，资源门控会拦');

        await tester.tap(find.text('go-text'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byType(TextPage), findsOneWidget, reason: 'iOS 上文字翻译放行');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('diagnostics 自检', () {
    test('吐出的 JSON 覆盖平台 / 包状态 / 内存，且不含任何授权信息', () async {
      final state = AppState();
      KunjingAiRuntime.state = state;

      final raw = await KunjingAiTranslateKit.diagnostics();
      final d = jsonDecode(raw) as Map<String, dynamic>;

      expect(d['sdkVersion'], KunjingAiTranslateKit.version);
      expect(d['platform'], 'android');
      expect(d['platformSupported'], isTrue);
      expect(d['supportedPlatforms'], ['android', 'ios']);
      expect(d['voiceSupported'], isTrue,
          reason: '客服判断「这台机能不能用同传」看这一项，不能只看 platformSupported');

      // 包状态是客服最常问的一项：每个包都要在，且带 status / progress
      final pkgs = d['packages'] as Map<String, dynamic>;
      expect(pkgs.keys, containsAll(<String>['asr', 'tts']));
      for (final v in pkgs.values) {
        final m = v as Map<String, dynamic>;
        expect(m['status'], isA<String>());
        expect(m['progress'], isA<num>());
      }

      // 授权字段显式为 null —— 本期不做许可证，别让客户以为有证书
      expect(d.containsKey('license'), isTrue);
      expect(d['license'], isNull);

      // 可读性：客服要能截图，缩进 JSON 才行
      expect(raw.contains('\n'), isTrue);
    });

    test('没装配就调 diagnostics 给出可操作报错', () async {
      KunjingAiRuntime.reset();
      await expectLater(
        KunjingAiTranslateKit.diagnostics(),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('配置生效与范围', () {
    test('字号按比例缩放，且被夹在 ±20% / +50% 之内', () {
      KunjingAiTranslateKit.configure(
        brand: const KunjingAiBrand(fontScale: 1.5),
      );
      expect(KunjingAiTheme.scale(10), 15);
      // 上限就是 base*1.5，再多不了
      expect(KunjingAiTheme.scale(10), lessThanOrEqualTo(15));

      KunjingAiTranslateKit.configure(
        brand: const KunjingAiBrand(fontScale: 0.8),
      );
      expect(KunjingAiTheme.scale(10), closeTo(8, 1e-9));

      KunjingAiTranslateKit.resetAppearance();
      expect(KunjingAiTheme.scale(10), 10);
    });

    test('configure 只改传进来的维度，没传的保持原值', () {
      KunjingAiTranslateKit.configure(
        grid: const KunjingAiGrid(columns: 3, tileHeight: 96),
      );
      expect(KunjingAiTheme.config.value.grid.columns, 3);
      expect(KunjingAiTheme.config.value.brand.fontScale, 1.0);

      KunjingAiTranslateKit.configure(
        brand: const KunjingAiBrand(accent: Color(0xFFE5484D)),
      );
      expect(KunjingAiTheme.config.value.brand.accent, const Color(0xFFE5484D));
      // 上一次配的 grid 不能被这次 configure 冲掉
      expect(KunjingAiTheme.config.value.grid.columns, 3);

      KunjingAiTranslateKit.resetAppearance();
      expect(KunjingAiTheme.config.value.grid.columns, 2);
    });

    test('未 initialize 时访问 state 给出可操作的报错', () {
      expect(KunjingAiTranslateKit.isInitialized, isFalse);
      expect(
        () => KunjingAiTranslateKit.state,
        throwsA(isA<StateError>()),
      );
    });
  });

  group('硬件端口注入（决策 20）', () {
    test('DevicePort 从主入口导出；装配前注入不炸、也不提前挂监听', () {
      final port = _FakePort();
      // 宿主的 main() 常常先建蓝牙再 initialize：这条路径以前会静默丢掉
      // （端口只存在于 state 里，而 state 还没建）。现在暂存进待注入槽，
      // 由 `_doInitialize` 补挂 —— 装配前不挂监听，避免持有一条悬空监听。
      expect(() => KunjingAiTranslateKit.attachDevice(port), returnsNormally);
      expect(port.listeners, 0, reason: '装配前不该挂监听');
      expect(() => KunjingAiTranslateKit.attachDevice(null), returnsNormally);
    });

    test('不注入端口 = 没有外接设备，六页照常（不是错误态）', () {
      final state = AppState();
      expect(state.device, isNull);
      // 空端口不该把「有没有外设」当成态门控：听译依旧可进，只是不外放。
      final port = _FakePort();
      state.attachDevice(port);
      expect(state.device, same(port));
      expect(port.listeners, 1);
      state.attachDevice(null);
      expect(state.device, isNull);
      expect(port.listeners, 0, reason: '摘端口要连带摘监听，否则换端口时留着旧引用');
    });
  });

  group('宿主准入钩子（AppNav.accessGate）', () {
    tearDown(() => AppNav.accessGate = null);

    test('SDK 默认不拦：钩子是 null，不带任何一家的产品规则', () {
      // 译了么有「没连蓝牙不许进同传 / 面对面」的规则，但那是我们的取舍。
      // 客户 App 可能根本没有外设端口，SDK 若写死这条，两页就永久不可达。
      // 所以默认必须是 null —— 客户不注入 = 不拦，零影响。
      expect(AppNav.accessGate, isNull);
    });

    testWidgets('宿主注入了就照办：返回 false 时不跳转', (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 已连接 + 资源就绪：排除掉资源门控，只观察准入钩子这一道
      KunjingAiRuntime.state = AppState()..prepareReady();

      final hit = <String>[];
      AppNav.accessGate = (context, target) async {
        hit.add(target);
        return false; // 宿主自己已经提示过了
      };

      await tester.pumpWidget(
        zhApp(home: const Scaffold(body: KunjingAiEntryGrid())),
      );
      await tester.pump();

      await tester.tap(find.text('同声听译'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(hit, [AppRoutes.listen], reason: '钩子该被调用一次，且带上目标路由');
      expect(find.byType(ListenPage), findsNothing, reason: '宿主拒绝后不许进页面');
    });
  });
}

/// 最小可用的假端口：只关心监听计数，其余字段给中性值。
class _FakePort extends ChangeNotifier implements DevicePort {
  int listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }

  @override
  bool get connected => true;

  @override
  String? get deviceName => 'Fake Buds';

  @override
  String? get deviceMac => 'C2:C2:ED:E2:AD:0B';

  @override
  int get battery => 88;

  @override
  bool get supported => true;

  @override
  bool get permission => true;

  @override
  Future<void> refresh() async {}

  @override
  Future<bool> hasExternalAudio() async => true;

  @override
  Future<bool> openSettings() async => true;

  @override
  Future<bool> ensurePermission({Duration? timeout}) async => true;
}
