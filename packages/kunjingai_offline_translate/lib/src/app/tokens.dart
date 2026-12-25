import 'package:flutter/material.dart';

import '../api/kunjingai_config.dart';
import '../api/kunjingai_theme.dart';

/// 1:1 对齐 高保真原型.html 的 CSS 变量（:root 深色 / html[data-theme="light"] 浅色）。
/// 所有色值、圆角、间距均取自原型内联 CSS，勿随意改动。
class Tokens {
  Tokens._();

  // ---- 浅色（html[data-theme="light"]）----
  static const lightAccent = Color(0xFF2AA88F);
  static const lightAccentDeep = Color(0xFF1F8A73);
  static const lightAccentSoft = Color(0x1A2AA88F); // rgba(42,168,143,.10)
  static const lightAccentLine = Color(0x4D2AA88F); // rgba(42,168,143,.30)
  static const lightBg = Color(0xFFF5F6F8);
  static const lightPanel = Color(0xFFFFFFFF);
  static const lightPanel2 = Color(0xFFEEF0F3);
  static const lightCard = Color(0xFFFFFFFF);
  static const lightCard2 = Color(0xFFF3F4F7);
  static const lightLine = Color(0xFFE4E7EC);
  static const lightLine2 = Color(0x1F000000); // rgba(0,0,0,.12) --line-2
  static const lightT1 = Color(0xFF1A1D21);
  static const lightT2 = Color(0xFF5B616B);
  static const lightT3 = Color(0xFF8A9099);

  // ---- 深色（:root）----
  static const darkAccent = Color(0xFF1F9D82);
  static const darkAccentDeep = Color(0xFF178068);
  static const darkAccentSoft = Color(0x241F9D82); // rgba(31,157,130,.14)
  static const darkAccentLine = Color(0x5C1F9D82); // rgba(31,157,130,.36)
  static const darkBg = Color(0xFF0B0C0E);
  static const darkPanel = Color(0xFF0E1013);
  static const darkPanel2 = Color(0xFF141519);
  static const darkCard = Color(0xFF131519);
  static const darkCard2 = Color(0xFF181B20);
  static const darkLine = Color(0xFF21242A);
  static const darkLine2 = Color(0x24FFFFFF); // rgba(255,255,255,.14) --line-2
  static const darkT1 = Color(0xFFF3F4F6);
  static const darkT2 = Color(0xFF8B9099);
  static const darkT3 = Color(0xFF5F656D);

  // ---- 固定色：原型写死 rgba，不随主题变化 ----
  static const white05 = Color(0x0DFFFFFF); // rgba(255,255,255,.05) 顶栏返回按钮底
  static const white06 = Color(0x0FFFFFFF); // rgba(255,255,255,.06) 圆形播放按钮 / ghost 按钮底

  // ---- 功能色（两套共用）----
  static const ok = Color(0xFF34D399);
  static const warn = Color(0xFFF5B453);
  static const danger = Color(0xFFFF5A5A);
  static const battery = Color(0xFF5EC99A);

  // ---- 圆角（--r:18px / --r-sm:12px）----
  static const r = 18.0;
  static const rSm = 12.0;
  static const rCard = 18.0; // .card
  static const rHero = 24.0; // .hero
  static const rDock = 22.0; // .dock-cell
  static const rNoise = 20.0; // .noise-card
  static const rDlg = 22.0; // .dlg / .sheet

  // ---- 间距（原型 .body / .topnav / .tabbar）----
  static const bodyPadH = 18.0;
  static const bodyPadBottom = 28.0;
  static const bodyHasTabBottom = 96.0;
  static const bodyHasSafeTop = 56.0;
  static const topnavPadTop = 52.0;
  static const topnavPadH = 16.0;
  static const topnavPadBottom = 10.0;
  static const tabbarHeight = 76.0;
  static const secMarginTop = 22.0;
  static const secMarginBottom = 12.0;

  /// 从 BuildContext 读取当前主题下的原型色板。
  ///
  /// 两件事按顺序发生，谁都没配时**直接返回 const 色板**（golden 因此一个像素都不动）：
  ///   1. 客户给了 [KunjingAiPalette] → 逐个字段覆盖，缺的字段保持基线；
  ///   2. 客户给了 `brand.accent` → 当场派生整套强调色（deep 压暗 18%、
  ///      soft 10% 透明、line 30% 透明）。三个派生值对齐设计基线里的默认色
  ///      （#2AA88F → #1F8A73 / 10% / 30%），所以不配品牌色时结果与 const 逐像素一致。
  static Palette of(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final base = dark ? Palette.dark : Palette.light;
    final config = KunjingAiTheme.config.value;
    final palette = config.palette;
    var out = (palette == null || palette.isEmpty) ? base : base.merge(palette);
    final brand = config.brand.accent;
    if (brand != null) out = out.withAccent(brand, override: palette);
    return out;
  }
}

class Palette {
  final Color accent, accentDeep, accentSoft, accentLine;
  final Color bg, panel, panel2, card, card2, line, line2;

  /// 语种胶囊专属描边，默认与 [line] 同色。
  final Color pillLine;

  /// 页面背景渐变（顶 → 底）。null = 纯色 [bg]。
  final List<Color>? bgGradient;

  /// 渐变色标位置；null = 均匀铺开。
  final List<double>? bgGradientStops;

  /// 弹窗 / 抽屉 / 浮层的面。默认与 [panel2] 同值 —— 原型里这两处本来就一个色，
  /// 拆成两个字段只是为了让客户能单独抬高弹窗（追豆的弹窗比卡片亮一档）。
  final Color elevated;
  final Color t1, t2, t3;

  /// 弹窗右侧主按钮（「保存」「去资源包」「删除」等）与历史左滑删除胶囊的底色/文字色。
  /// 默认跟随 [accent]/[onAccent]；客户可通过 [KunjingAiPalette.primaryBg/primaryFg]
  /// 覆盖（awei ai 弹窗统一黑底黄字）。
  final Color primaryBg, primaryFg;

  /// 客户显式指定的 accent 底主按钮文字色；null = 按 [onAccent] 自动对比度选。
  final Color? accentFgOverride;

  const Palette({
    required this.accent,
    required this.accentDeep,
    required this.accentSoft,
    required this.accentLine,
    required this.bg,
    this.bgGradient,
    this.bgGradientStops,
    required this.panel,
    required this.panel2,
    required this.card,
    required this.card2,
    required this.elevated,
    required this.line,
    required this.line2,
    required this.t1,
    required this.t2,
    required this.t3,
    required this.primaryBg,
    required this.primaryFg,
    this.accentFgOverride,
    Color? pillLine,
  }) : pillLine = pillLine ?? line;

  /// 主色上的前景色（按钮文字 / 图标）。
  ///
  /// **不能写死白色**：客户主色可能是浅钢蓝（追豆 `#68A6C5`），白字只有
  /// 2.76 : 1，实测在户外根本看不清；深字是 6.80 : 1。
  ///
  /// 判据用「白字对比度够不够」而不是「亮度阈值」：亮度阈值在
  /// `#2AA88F`（默认主色，2.98 : 1）和浅蓝之间没有干净的分界，取 0.35 会把
  /// 默认主色翻成深字 —— 整套界面变样。对比度 2.8 是三条实测色值共同的
  /// 分界线（默认 2.98 白字 / VUB 3.64 白字 / 追豆 2.76 深字）。
  /// 页面背景用的渐变（null = 不渐变，保持纯色 [bg]）。
  LinearGradient? get bgLinearGradient {
    if (bgGradient == null) return null;
    final stops = bgGradientStops;
    final validStops = stops != null &&
        stops.length == bgGradient!.length &&
        stops.first >= 0 &&
        stops.last <= 1;
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: bgGradient!,
      stops: validStops ? stops : null,
    );
  }

  Color get onAccent =>
      _contrast(accent, const Color(0xFFFFFFFF)) >= 2.8
          ? const Color(0xFFFFFFFF)
          : const Color(0xFF111111);

  /// accent 底主按钮（面对面「点击翻译」、文字翻译「翻译」）的文字色。
  /// 客户显式覆盖优先，否则按 accent 对比度自动选黑/白。
  Color get accentFg => accentFgOverride ?? onAccent;

  /// WCAG 相对对比度（1~21）。
  static double _contrast(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final hi = la > lb ? la : lb;
    final lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  /// 往白色方向提亮。深色底上「浮起来一层」的标准做法。
  static Color _lift(Color base, double amount) =>
      Color.lerp(base, const Color(0xFFFFFFFF), amount)!;

  /// 应用客户的色板覆盖。
  ///
  /// 派生链写死在这里，客户只给 7 个值就够了：
  ///   * `bg` 给了 → `panel`（顶栏 / 底栏 / 抽屉面）跟着抬到 [elevated]，
  ///     `panel2`（胶囊 / 输入框那种内凹底）由 `bg` 提亮 8%
  ///   * `card` 给了 → `card2`（次级卡片）与 `elevated` 缺省时按它提亮
  ///   * `line` 给了 → `line2` 跟同一个色（客户说「不要分隔线」时两处都不能留）
  Palette merge(KunjingAiPalette o) {
    final nBg = o.bg ?? bg;
    final nCard = o.card ?? card;
    final nElevated = o.elevated ?? (o.card != null ? _lift(nCard, 0.06) : elevated);
    final nLine = o.line ?? line;
    return Palette(
      accent: o.accent ?? accent,
      accentDeep: o.accentDeep ?? accentDeep,
      accentSoft: o.accentSoft ?? accentSoft,
      accentLine: o.accentLine ?? accentLine,
      bg: nBg,
      bgGradient: o.bgGradient ?? bgGradient,
      bgGradientStops: o.bgGradientStops ?? bgGradientStops,
      panel: o.panel ?? (o.bg != null ? nElevated : panel),
      panel2: o.panel2 ?? o.fill ?? (o.bg != null ? _lift(nBg, 0.08) : panel2),
      card: nCard,
      card2: o.card2 ?? (o.card != null ? _lift(nCard, 0.06) : card2),
      elevated: nElevated,
      line: nLine,
      line2: o.line2 ?? (o.line != null ? nLine : line2),
      pillLine: o.pillLine ?? (o.line != null ? nLine : pillLine),
      t1: o.t1 ?? t1,
      t2: o.t2 ?? t2,
      t3: o.t3 ?? t3,
      primaryBg: o.primaryBg ?? primaryBg,
      primaryFg: o.primaryFg ?? primaryFg,
      accentFgOverride: o.accentFg ?? accentFgOverride,
    );
  }

  /// 换主色，派生出与之匹配的 deep / soft / line。
  ///
  /// 只换强调色，不动背景 / 文字 / 分隔线 —— 那几层是原型 1:1 的设计基线，
  /// 客户换主色是想让自己的品牌色出现在按钮和进度条上，不是想把整个界面重刷。
  Palette withAccent(Color accent, {KunjingAiPalette? override}) {
    // 新主色对应的前景色（与 [onAccent] 同一判据）。
    final nextOnAccent = _contrast(accent, const Color(0xFFFFFFFF)) >= 2.8
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF111111);
    return Palette(
      accent: accent,
      accentDeep: Color.lerp(accent, const Color(0xFF000000), 0.18)!,
      accentSoft: accent.withValues(alpha: 0.10),
      accentLine: accent.withValues(alpha: 0.30),
      bg: bg,
      bgGradient: bgGradient,
      bgGradientStops: bgGradientStops,
      panel: panel,
      panel2: panel2,
      card: card,
      card2: card2,
      elevated: elevated,
      line: line,
      line2: line2,
      pillLine: pillLine,
      t1: t1,
      t2: t2,
      t3: t3,
      // 换主色时：只有「客户没显式覆盖」的 primaryBg/primaryFg 才跟着新主色重算；
      // 显式覆盖过的（如拍问 primaryFg=#FFFFFF）必须原样保留。
      primaryBg: (override?.primaryBg == null && primaryBg == this.accent)
          ? accent
          : primaryBg,
      primaryFg: (override?.primaryFg == null && primaryFg == onAccent)
          ? nextOnAccent
          : primaryFg,
      // 显式 accentFg 原样保留；没显式给时 getter 自动按新 accent 重算。
      accentFgOverride: accentFgOverride,
    );
  }

  static const light = Palette(
    accent: Tokens.lightAccent,
    accentDeep: Tokens.lightAccentDeep,
    accentSoft: Tokens.lightAccentSoft,
    accentLine: Tokens.lightAccentLine,
    bg: Tokens.lightBg,
    panel: Tokens.lightPanel,
    panel2: Tokens.lightPanel2,
    card: Tokens.lightCard,
    card2: Tokens.lightCard2,
    elevated: Tokens.lightPanel2,
    line: Tokens.lightLine,
    line2: Tokens.lightLine2,
    t1: Tokens.lightT1,
    t2: Tokens.lightT2,
    t3: Tokens.lightT3,
    primaryBg: Tokens.lightAccent,
    primaryFg: Color(0xFFFFFFFF),
  );

  static const dark = Palette(
    accent: Tokens.darkAccent,
    accentDeep: Tokens.darkAccentDeep,
    accentSoft: Tokens.darkAccentSoft,
    accentLine: Tokens.darkAccentLine,
    bg: Tokens.darkBg,
    panel: Tokens.darkPanel,
    panel2: Tokens.darkPanel2,
    card: Tokens.darkCard,
    card2: Tokens.darkCard2,
    elevated: Tokens.darkPanel2,
    line: Tokens.darkLine,
    line2: Tokens.darkLine2,
    t1: Tokens.darkT1,
    t2: Tokens.darkT2,
    t3: Tokens.darkT3,
    primaryBg: Tokens.darkAccent,
    primaryFg: Color(0xFFFFFFFF),
  );
}
