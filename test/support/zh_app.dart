import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';

/// 测试用的「中文宿主 App」。
///
/// 为什么必须显式钉住而不是靠默认值：
///   * SDK 的文案跟随宿主 locale。`MaterialApp` 不给 `locale` 时取系统语言，
///     而它的默认 `supportedLocales` **只有 `en_US`** —— 中文会被解析成英文，
///     所有中文断言一起红，且红不红取决于跑测机器的区域设置。
///   * 只写 `locale: Locale('zh')` 不够：zh 不在默认 `supportedLocales` 里，
///     会被解析回 `en_US`；只写 `supportedLocales: [zh]` 又会因为缺
///     `GlobalMaterialLocalizations` 抛「zh 不被所有 delegate 支持」。
///
/// 两个一起给才对。要验证英文 / 表外语言见 `l10n_test.dart`。
Widget zhApp({
  required Widget home,
  ThemeData? theme,
  bool debugShowCheckedModeBanner = true,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: debugShowCheckedModeBanner,
    locale: const Locale('zh'),
    supportedLocales: const [Locale('zh')],
    localizationsDelegates: const [
      AppStringsDelegate(),
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: theme,
    home: home,
  );
}
