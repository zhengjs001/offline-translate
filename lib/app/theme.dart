import 'package:flutter/material.dart';

/// 浅 / 深主题定义（03 §13.7）。
/// 默认浅色，主色 #2AA88F；深色主色 #3ED3B0。
class AppTheme {
  static const Color lightPrimary = Color(0xFF2AA88F);
  static const Color darkPrimary = Color(0xFF3ED3B0);

  static ThemeData get light => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: lightPrimary,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF5F6F8),
      );

  static ThemeData get dark => ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: darkPrimary,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF0B0C0E),
      );
}
