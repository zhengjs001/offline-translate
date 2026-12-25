import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

/// 「译了么」宿主专属色板（12-25 改版高保真原型 V1.0 `.phone` 变量 1:1）。
///
/// 为什么放在宿主而不是改 SDK 默认色：
///   * SDK 默认色板是给**客户**的基线（青绿主色），客户皮肤（VUB / 追豆 / awei /
///     拍问）都建立在它之上；译了么改版不能把客户一起带着变；
///   * 新稿是「浅色黑主色 #242424、深色浅主色 #F1F0F5」—— accent 与背景**反相**，
///     而 SDK 的 `KunjingAiPalette` 是一份值同时 merge 到浅/深两份基线；
///     所以按当前 themeMode 注入对应的**整套**色板（两份都显式写全，不依赖派生）。
///
/// 用法：App 启动 / `AppState.themeMode` 变化时 `KunjingAiTheme.apply(BrandPalette.of(mode))`，
/// 见 `lib/app/app.dart`。SDK 六页全部经 `Tokens.of(context)` 取值，自动跟随。
class BrandPalette {
  const BrandPalette._();

  /// 浅色：白底 + 黑主色（原型：--accent #242424 / --bg #fff / --card #f4f4f4）。
  static const light = KunjingAiConfig(
    palette: KunjingAiPalette(
      accent: Color(0xFF242424),
      accentDeep: Color(0xFF111111),
      accentSoft: Color(0x0E242424), // rgba(36,36,36,.055)
      accentLine: Color(0x29242424), // rgba(36,36,36,.16)
      bg: Color(0xFFFFFFFF),
      panel: Color(0xFFFFFFFF),
      panel2: Color(0xFFF4F4F4),
      card: Color(0xFFF4F4F4),
      card2: Color(0xFFF4F4F4),
      elevated: Color(0xFFF4F4F4),
      fill: Color(0xFFF4F4F4),
      line: Color(0xFFF0F0F2),
      line2: Color(0x14000000), // rgba(0,0,0,.08)
      pillLine: Color(0xFFF0F0F2),
      t1: Color(0xFF18181A),
      t2: Color(0xFF8E8E93),
      t3: Color(0xFFB8B8BD),
      primaryBg: Color(0xFF242424),
      primaryFg: Color(0xFFFFFFFF),
    ),
  );

  /// 深色：深底 #161618 + 磁贴 #2A2B30 + 文字/主色 #F1F0F5（原型 `html[data-theme="dark"] .phone`）。
  static const dark = KunjingAiConfig(
    palette: KunjingAiPalette(
      accent: Color(0xFFF1F0F5),
      accentDeep: Color(0xFFD9D8E0),
      accentSoft: Color(0x14F1F0F5), // rgba(241,240,245,.08)
      accentLine: Color(0x38F1F0F5), // rgba(241,240,245,.22)
      bg: Color(0xFF161618),
      panel: Color(0xFF161618),
      panel2: Color(0xFF2A2B30),
      card: Color(0xFF222327),
      card2: Color(0xFF2A2B30),
      elevated: Color(0xFF2A2B30),
      fill: Color(0xFF2A2B30),
      line: Color(0xFF2C2D32),
      line2: Color(0x24FFFFFF), // rgba(255,255,255,.14)
      pillLine: Color(0xFF2C2D32),
      t1: Color(0xFFF1F0F5),
      t2: Color(0xFFA3A3AC),
      t3: Color(0xFF6F6F78),
      primaryBg: Color(0xFFF1F0F5),
      primaryFg: Color(0xFF17171A),
    ),
  );

  /// 供给定 [ThemeMode] 使用的整套配置（非深色一律按浅色）。
  static KunjingAiConfig of(ThemeMode mode) => mode == ThemeMode.dark ? dark : light;
}
