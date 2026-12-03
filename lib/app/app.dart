import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'router.dart';
import 'theme.dart';
import '../core/app_state.dart';
import '../core/download_foreground.dart';
import '../core/l10n/app_strings.dart';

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

class _OfflineTranslateAppState extends State<OfflineTranslateApp> {
  late final AppState _appState = widget.state ?? AppState();

  /// 原生侧（点通知「已下载完成」）跳转用。
  ///
  /// 刻意用**实例字段**而不是全局静态 key：widget 测试里会连续 pump 多个
  /// App，共享一个 GlobalKey 会撞上 duplicate key 断言。
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    // 点通知「已下载完成」→ 回资源页。
    //
    // 通知是原生侧发起的入口，没有 BuildContext 可用，所以走一条全局回调 +
    // 全局 Navigator key。桌面端 / 测试环境 `supported` 为 false，整段空转。
    DownloadForeground.onOpenRoute = _openRouteFromNotice;
    DownloadForeground.installRouteChannel();
  }

  void _openRouteFromNotice(String route) {
    _navigatorKey.currentState?.pushNamed(route);
  }

  @override
  void dispose() {
    DownloadForeground.onOpenRoute = null;
    _appState.dispose();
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
              : AppRoutes.consent,
          onGenerateRoute: AppRouter.onGenerateRoute,
          builder: (context, child) => child ?? const SizedBox.shrink(),
        ),
      ),
    );
  }
}
