import 'package:flutter/material.dart';

/// 品牌外观配置。
///
/// 设计原则（07 §7）：SDK **只接受「一个主色 + 一个字号刻度」**，不接受客户传
/// 完整 [ThemeData]。原因是六页里 300+ 处颜色/字号是写死的设计基线（原型 1:1
/// 还原），换成客户的 ThemeData 会把间距、圆角、字号一起打乱，最后既不像原
/// 产品也不像客户的 App。
///
/// 想改的东西只有三样，全部有安全边界：
///   * [accent]      —— 主色。按钮、选中态、进度条、强调文字都跟着它走。
///   * [fontScale]   —— 字号刻度。客户界面偏大的（老年机、车载）调到 1.1~1.2。
///   * [brightness]  —— 深浅色。不传则跟随系统（[ThemeMode.system]）。
@immutable
class KunjingAiBrand {
  const KunjingAiBrand({
    this.accent,
    this.fontScale = 1.0,
    this.brightness,
  }) : assert(fontScale >= 0.8 && fontScale <= 1.5,
            'fontScale 只允许 0.8~1.5：再大会把六宫格标题压成两行、实测溢出');

  /// 客户品牌主色。null = 用 SDK 默认色（译了么蓝）。
  final Color? accent;

  /// 字号刻度。1.0 = 设计基线。
  final double fontScale;

  /// 强制深浅色。null = 跟随系统。
  final Brightness? brightness;

  KunjingAiBrand copyWith({
    Color? accent,
    double? fontScale,
    Brightness? brightness,
  }) {
    return KunjingAiBrand(
      accent: accent ?? this.accent,
      fontScale: fontScale ?? this.fontScale,
      brightness: brightness ?? this.brightness,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KunjingAiBrand &&
      other.accent == accent &&
      other.fontScale == fontScale &&
      other.brightness == brightness;

  @override
  int get hashCode => Object.hash(accent, fontScale, brightness);
}

/// 首页六宫格的布局参数。
///
/// 为什么让客户配置：客户 App 的首页往往已经有自己的宫格体系（三列、四列、
/// 带角标），SDK 的六宫格塞进去要能对齐人家的视觉节奏。给四个数就够了。
///
/// 注意 [columns] 只改「一行放几个」，六项内容的顺序不变；改到 3 列时最后一行
/// 只有一项，SDK 会按 [columns] 居中而不是拉伸。
@immutable
class KunjingAiGrid {
  const KunjingAiGrid({
    this.columns = 2,
    this.tileHeight = 99.5,
    this.gap = 14,
    this.radius = 22,
  })  : assert(columns >= 2 && columns <= 4, 'columns 只允许 2~4'),
        assert(tileHeight >= 64 && tileHeight <= 180, 'tileHeight 只允许 64~180'),
        assert(gap >= 0 && gap <= 32, 'gap 只允许 0~32');

  /// 每行几张卡。
  final int columns;

  /// 单卡高度。默认 99.5 是原型值。
  ///
  /// **这是 mainAxisExtent 而不是 childAspectRatio**：后者会按卡宽换算高度，
  /// 2 列换 3 列时三行累计漂移 31px（见 home_page 注释）。客户改列数时高度
  /// 必须锁死，不然宫格会和下面的内容打架。
  final double tileHeight;

  /// 横竖间距。
  final double gap;

  /// 单卡圆角。
  final double radius;

  KunjingAiGrid copyWith({
    int? columns,
    double? tileHeight,
    double? gap,
    double? radius,
  }) {
    return KunjingAiGrid(
      columns: columns ?? this.columns,
      tileHeight: tileHeight ?? this.tileHeight,
      gap: gap ?? this.gap,
      radius: radius ?? this.radius,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KunjingAiGrid &&
      other.columns == columns &&
      other.tileHeight == tileHeight &&
      other.gap == gap &&
      other.radius == radius;

  @override
  int get hashCode => Object.hash(columns, tileHeight, gap, radius);
}

/// 一次 [KunjingAiTranslateKit.configure] 的完整快照。
@immutable
class KunjingAiConfig {
  const KunjingAiConfig({
    this.brand = const KunjingAiBrand(),
    this.grid = const KunjingAiGrid(),
  });

  final KunjingAiBrand brand;
  final KunjingAiGrid grid;

  KunjingAiConfig copyWith({KunjingAiBrand? brand, KunjingAiGrid? grid}) {
    return KunjingAiConfig(brand: brand ?? this.brand, grid: grid ?? this.grid);
  }

  @override
  bool operator ==(Object other) =>
      other is KunjingAiConfig && other.brand == brand && other.grid == grid;

  @override
  int get hashCode => Object.hash(brand, grid);
}
