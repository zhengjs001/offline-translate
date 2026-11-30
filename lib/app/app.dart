import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'router.dart';
import 'theme.dart';
import '../core/app_state.dart';
import '../core/l10n/app_strings.dart';

/// 应用根组件（一期：主题 / 语言切换可交互，12 屏为桩骨架）。
class OfflineTranslateApp extends StatefulWidget {
  /// 测试可注入预置状态（如已连接 / 已下载）；生产不传。
  final AppState? state;

  const OfflineTranslateApp({super.key, this.state});

  @override
  State<OfflineTranslateApp> createState() => _OfflineTranslateAppState();
}

class _OfflineTranslateAppState extends State<OfflineTranslateApp> {
  late final AppState _appState = widget.state ?? AppState();

  @override
  void dispose() {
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
          initialRoute: AppRoutes.home,
          onGenerateRoute: AppRouter.onGenerateRoute,
          builder: (context, child) => child ?? const SizedBox.shrink(),
        ),
      ),
    );
  }
}
