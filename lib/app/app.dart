import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:kunjingai_offline_translate/host.dart';

import '../core/bt_service.dart';
import '../features/noise/noise_audio.dart';
import '../features/noise/noise_controller.dart';
import 'brand_palette.dart';
import 'router.dart';
import 'host_routes.dart';

/// 监听路由栈顶变化，用来驱动白噪音的「进翻译页自动暂停 / 返回恢复」策略。
class _RouteWatcher extends NavigatorObserver {
  final ValueChanged<String?> onTopRoute;
  _RouteWatcher(this.onTopRoute);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    onTopRoute(route.settings.name);
    super.didPush(route, previousRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    onTopRoute(previousRoute?.settings.name);
    super.didPop(route, previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    onTopRoute(newRoute?.settings.name);
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    onTopRoute(previousRoute?.settings.name);
    super.didRemove(route, previousRoute);
  }
}

/// 应用根组件（一期：主题 / 语言切换可交互，12 屏为桩骨架）。
class OfflineTranslateApp extends StatefulWidget {
  /// 测试可注入预置状态（如已连接 / 已下载）；生产不传。
  final AppState? state;

  /// 仅测试用：跳过首启的协议同意页。生产环境**绝不**传 true，
  /// 否则等于绕过《个人信息保护法》要求的首次明示同意。
  final bool skipConsent;

  /// 仅测试用：给白噪音注入静默音频实现。
  final NoiseAudio? noiseAudio;

  const OfflineTranslateApp({
    super.key,
    this.state,
    this.skipConsent = false,
    this.noiseAudio,
  });

  @override
  State<OfflineTranslateApp> createState() => _OfflineTranslateAppState();
}

class _OfflineTranslateAppState extends State<OfflineTranslateApp>
    with WidgetsBindingObserver {
  late final AppState _appState = widget.state ?? AppState();

  /// 宿主的蓝牙状态源。SDK 不带蓝牙实现（见 `DevicePort`），由我们注入。
  /// 生命周期挂在 App 上：每建一个 App 就有一份，随 App dispose 一起收。
  late final BtService _bt = BtService();

  /// 白噪音 App 级状态（切 Tab 不中断；翻译页 / TTS 播报自动暂停、返回恢复）。
  late final NoiseController _noise = NoiseController(audio: widget.noiseAudio);
  late final _RouteWatcher _routeWatcher = _RouteWatcher(_onRouteChanged);

  /// 是否由本组件装的外设端口。只有自己装的才在自己 dispose 时卸掉 ——
  /// 测试注入的端口由测试自己管。
  bool _attachedOwnBt = false;

  /// 原生侧（点通知「已下载完成」）跳转用。
  ///
  /// 刻意用**实例字段**而不是全局静态 key：widget 测试里会连续 pump 多个
  /// App，共享一个 GlobalKey 会撞上 duplicate key 断言。
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  /// 回前台查蓝牙的节流时间戳。权限框 / 通知栏会连着触发 resumed，
  /// 不节流就是连着发一串平台调用，每次都起两个 profile 代理。
  DateTime? _lastBtRefresh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    // 12-25 改版：把宿主专属色板（浅色黑主色 / 深色浅主色）注入 SDK 的主题配置。
    // 必须在第一帧之前就位，否则首帧会闪一下 SDK 默认青绿主色。
    // 之后 themeMode 变化由监听同步（不要在 build 里写 notifier）。
    _syncBrandPalette();
    _appState.addListener(_syncBrandPalette);
    // 白噪音策略：TTS 开始合成 / 播报 → 自动暂停；结束后恢复。
    TtsService.instance.speaking.addListener(_onTtsChanged);
    TtsService.instance.preparing.addListener(_onTtsChanged);
    _onTtsChanged();
    // 注入外设端口并启动：不 await —— 蓝牙没授权 / 没有蓝牙都不该拖慢首帧，
    // 状态到了 AppState 会自己通知 UI 重画。
    //
    // 只在宿主还没注入过端口时才装自己的：widget 测试会传一个已经挂了桩端口的
    // AppState，无条件覆盖会把桩顶掉，断线断言全失效。
    if (_appState.device == null) {
      _attachedOwnBt = true;
      _appState.attachDevice(_bt);
      unawaited(_bt.start());
    }
    // 点通知「已下载完成」→ 回资源页。
    //
    // 通知是原生侧发起的入口，没有 BuildContext 可用，所以走一条全局回调 +
    // 全局 Navigator key。桌面端 / 测试环境 `supported` 为 false，整段空转。
    DownloadForeground.onOpenRoute = _openRouteFromNotice;
    DownloadForeground.installRouteChannel();

    // 12-14 需求：同传听译 / 面对面不再要求先连蓝牙外设。
    // 之前由宿主注入 `AppNav.accessGate = _deviceGate` 拦下这两页，现在取消注入：
    // 钩子保持 SDK 默认 null（不拦），客户 App 契约零影响，六页照常可达。
    // 蓝牙状态源仍注入（首页设备卡 / 顶栏徽标要看），只是不再当准入条件。
  }

  /// 当前 themeMode 对应的宿主色板同步给 SDK（`Tokens.of` 读它）。
  void _syncBrandPalette() {
    KunjingAiTheme.apply(BrandPalette.of(_appState.themeMode));
  }

  void _onRouteChanged(String? name) {
    _noise.setInSpeechRoute(
      name == AppRoutes.listen || name == AppRoutes.face || name == AppRoutes.text,
    );
  }

  void _onTtsChanged() {
    final tts = TtsService.instance;
    _noise.setTtsBusy(tts.speaking.value != null || tts.preparing.value != null);
  }

  /// 回到前台就补一次真实蓝牙状态。
  ///
  /// 原来是「冷启动查一次 + 靠 ACL_CONNECTED / ACL_DISCONNECTED 广播增量更新」，
  /// 实测有两个洞：① 用户跳系统设置连耳机，广播没把状态带回来，首页停在
  /// 「添加设备」；② 耳机断开后广播丢了，卡片一直显示已连接。广播在后台被 ROM
  /// 掐掉是常态，所以改成**前台每次主动核对**，广播只当加速通道。
  ///
  /// 只在 resumed 做：paused / inactive 时查到的状态没有意义，还会多占一次
  /// binder 往返。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final now = DateTime.now();
    final last = _lastBtRefresh;
    if (last != null && now.difference(last) < const Duration(milliseconds: 800)) {
      return;
    }
    _lastBtRefresh = now;
    unawaited(_bt.refresh());
  }

  /// 原生通知（「资源已下载完成」）被点击时进来。
  ///
  /// 两个平台的原文案不一样，这里统一收口：
  ///   * 安卓 `HostApp.ROUTE_RESOURCES` 是裸名 `"resources"`；
  ///   * iOS `BgBridge.routeResources` 直接给 SDK 常量 `"/s-resources"`。
  ///
  /// 裸名走 `pushNamed` 查不到任何页面（宿主的 `onGenerateRoute` 会落到首页兜底）——
  /// 安卓那边点通知其实是回首页，不是资源页。这里按裸名映射成 SDK 常量，
  /// 两个平台都落到资源页；**不改安卓常量**，因为改名要跟着 `pendingRoute` /
  /// intent extra 一起动，且旧版 App 里已经发出过这个字符串。
  void _openRouteFromNotice(String route) {
    final normalized = route.startsWith('/')
        ? route
        : switch (route) {
            'resources' => AppRoutes.resources,
            _ => route,
          };
    final ctx = _navigatorKey.currentContext;
    if (ctx == null) return;
    // `AppNav.go` 成功那一路要等页面被 pop 才返回（内部 await push），必须 unawaited。
    unawaited(AppNav.go(ctx, normalized));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _appState.removeListener(_syncBrandPalette);
    TtsService.instance.speaking.removeListener(_onTtsChanged);
    TtsService.instance.preparing.removeListener(_onTtsChanged);
    _noise.dispose();
    // 全局主题是静态的：不还原会把译了么的黑白色板泄漏给下一个 App 实例
    // （widget 测试连续 pump 多个 App，SDK 测试也会读到）。
    KunjingAiTheme.apply(const KunjingAiConfig());
    DownloadForeground.onOpenRoute = null;
    // 钩子是全局的：置 null 防止别处注入的钩子带着 state 串到下一个实例
    // （widget 测试会连续 pump 多个 App，上一个已 dispose 的 state 被点到就是
    // setState after dispose）。本 App 已不再注入，这一行是防御性收尾。
    AppNav.accessGate = null;
    _appState.dispose();
    if (_attachedOwnBt) _bt.dispose();
    super.dispose();
  }

  /// 界面语言 → MaterialApp.locale（14 种由 AppLang.locale 给出；跟随系统维持
  /// 原有行为落到中文，不跟测试机 / 系统 locale 飘）。
  Locale get _locale => _appState.appLang.locale ?? const Locale('zh');

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: _appState,
      child: AnimatedBuilder(
        animation: _appState,
        builder: (context, child) => MaterialApp(
          onGenerateTitle: (ctx) => AppStrings.of(ctx).t('appName'),
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          navigatorObservers: [_routeWatcher],
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: _appState.themeMode,
          locale: _locale,
          supportedLocales: AppStrings.supportedLocales,
          localizationsDelegates: const [
            AppStringsDelegate(),
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          // 首启（或协议升版）先过同意页；MaterialApp 只在首次构建时读 initialRoute，
          // 之后由同意页 pushReplacement 进主界面。
          initialRoute: (widget.skipConsent || _appState.consentGranted)
              ? AppRoutes.home
              : HostRoutes.consent,
          onGenerateRoute: AppRouter.onGenerateRoute,
          builder: (context, child) => NoiseScope(
            controller: _noise,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }
}
