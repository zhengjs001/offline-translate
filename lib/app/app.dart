import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:kunjingai_offline_translate/host.dart';

import '../core/bt_service.dart';
import 'router.dart';
import 'host_routes.dart';

/// 应用根组件（一期：主题 / 语言切换可交互，12 屏为桩骨架）。
class OfflineTranslateApp extends StatefulWidget {
  /// 测试可注入预置状态（如已连接 / 已下载）；生产不传。
  final AppState? state;

  /// 仅测试用：跳过首启的协议同意页。生产环境**绝不**传 true，
  /// 否则等于绕过《个人信息保护法》要求的首次明示同意。
  final bool skipConsent;

  const OfflineTranslateApp({super.key, this.state, this.skipConsent = false});

  @override
  State<OfflineTranslateApp> createState() => _OfflineTranslateAppState();
}

class _OfflineTranslateAppState extends State<OfflineTranslateApp>
    with WidgetsBindingObserver {
  late final AppState _appState = widget.state ?? AppState();

  /// 宿主的蓝牙状态源。SDK 不带蓝牙实现（见 `DevicePort`），由我们注入。
  /// 生命周期挂在 App 上：每建一个 App 就有一份，随 App dispose 一起收。
  late final BtService _bt = BtService();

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

    // 译了么自己的准入规则：没连蓝牙外设就不许进同传 / 面对面。
    //
    // 这条**刻意不写进 SDK**：客户 App 可能根本没有外设端口，写死等于把那两页
    // 变成永久不可达。SDK 只留一个默认 null 的钩子（`AppNav.accessGate`），
    // 规则由宿主注入 —— 见 [_deviceGate]。
    AppNav.accessGate = _deviceGate;
  }

  /// 设备准入：同传 / 面对面要求先连上蓝牙外设。
  ///
  /// 为什么只拦这两页：它们要麦克风常开 + 外放，没戴耳机时对方的声音会被自己的
  /// 麦克风录进下一句（自听自答）。文字 / 拍照翻译不需要外设，一律放行。
  ///
  /// 返回 false 时**不会**发生跳转：用户得先回去连设备，再点一次宫格。
  Future<bool> _deviceGate(BuildContext context, String target) async {
    if (target != AppRoutes.listen && target != AppRoutes.face) return true;
    if (_appState.deviceConnected) return true;
    if (!context.mounted) return false;

    final action = await showGateDialog(
      context,
      icon: 'bluetooth',
      title: context.t('gd.devTitle'),
      subtitle: context.t('gd.devSub'),
      okText: context.t('gd.connect'),
      result: 'connect',
    );
    if (action == 'connect') {
      // 「去连接」和首页设备卡是同一下：跳系统蓝牙设置，配对由系统界面完成。
      unawaited(_appState.openBluetoothSettings());
    }
    return false;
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
    DownloadForeground.onOpenRoute = null;
    // 钩子是全局的：不摘掉会带着这个 App 的 state 串到下一个实例（widget 测试
    // 会连续 pump 多个 App，上一个已 dispose 的 state 被点到就是 setState after dispose）。
    AppNav.accessGate = null;
    _appState.dispose();
    if (_attachedOwnBt) _bt.dispose();
    super.dispose();
  }

  Locale get _locale => switch (_appState.appLang) {
        AppLang.en => const Locale('en'),
        _ => const Locale('zh'),
      };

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
          builder: (context, child) => child ?? const SizedBox.shrink(),
        ),
      ),
    );
  }
}
