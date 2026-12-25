import 'package:flutter/material.dart';

/// 宿主的 Material 主题（12-25 改版后对齐原型：浅色白底 + 黑主色 #242424，
/// 深色 #161618 + 浅主色 #F1F0F5）。
///
/// 只负责 Material 基础面（scaffold 底色、输入框/弹窗的默认配色）；
/// SDK 页面内部颜色仍由 `Tokens.of(context)` 从宿主注入的
/// `BrandPalette`（`KunjingAiTheme.config`）里取，两者在这里保持同一套值。
class AppTheme {
  /// 原型浅色：--accent #242424，--bg #ffffff。
  static const Color lightPrimary = Color(0xFF242424);
  static const Color lightBg = Color(0xFFFFFFFF);

  /// 原型深色：--accent #f1f0f5，--bg #161618。
  static const Color darkPrimary = Color(0xFFF1F0F5);
  static const Color darkBg = Color(0xFF161618);

  static ThemeData get light => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: lightPrimary,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: lightBg,
      );

  static ThemeData get dark => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: darkPrimary,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: darkBg,
      );
}
