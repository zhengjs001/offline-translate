import 'package:flutter/foundation.dart' show listEquals;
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
    this.palette,
    this.chrome = const KunjingAiChrome(),
    this.hairlineBorder = true,
    this.dialogAnimation = false,
    this.dialogStyle = KunjingAiDialogStyle.classic,
  });

  final KunjingAiBrand brand;
  final KunjingAiGrid grid;

  /// 色板覆盖。null = 一个都不改（用 SDK 设计基线）。
  ///
  /// 每个字段单独可选：客户只给主色就不传它，只改卡片色就只传 [KunjingAiPalette.card]。
  final KunjingAiPalette? palette;

  /// 顶栏形态。默认 [KunjingAiTopNav.normal]（SDK 自己画顶栏）。
  final KunjingAiChrome chrome;

  /// 「常规 1px 细描边」总开关（默认 `true` = 设计基线）。
  ///
  /// 传 `false` 去掉下列 **9 处** 的 `line` / `line2` 静态描边 —— 适用于客户界面是
  /// 「白卡片 + 浅灰底」、卡片本身不画线时（如 awei ai）：
  ///
  ///   1. 面对面底部两枚大麦克风按钮 —— `face/face_page.dart` `_micBtn`
  ///   2. 面对面录音浮层卡片 —— `face/face_page.dart` `_overlay`
  ///   3. 面对面对话气泡卡片 —— `face/face_page.dart` 气泡 `Container`
  ///   4. 语种栏的两枚语种胶囊（语言列表 / 语言选择入口）—— `shared/proto_widgets.dart`
  ///      `LangBar` 里的 `_LangPill`，听译 / 面对面 / 文字翻译 / 拍译四页共用
  ///   5. 圆形播放键在无音频态（`textOnly: true`）的描边 —— `shared/proto_widgets.dart`
  ///      `SpeakCircle`（有音频态画的是 `accentLine`，不受本开关影响）
  ///   6. 文字翻译页输入框 —— `text/text_page.dart`
  ///   7. 文字翻译页译文（输出）框 —— `text/text_page.dart`
  ///   8. 文字翻译页次按钮 —— `text/text_page.dart` 的 `_TextBtn`（主按钮本来就不画线）
  ///   9. 顶栏返回方块 —— `shared/proto_scaffold.dart` `ProtoTopNav`，仅 `normal` 模式画；
  ///      `minimal` / `none` 本身不画方块
  ///
  /// **不影响**：[KunjingAiPalette.line] 自身的取值、分隔线、弹窗描边、选中态
  /// （`accentLine`）、其余卡片 / 列表 / 面板的描边、`tok` 里的 `line2` 常量 —— 这些照旧。
  /// 改动上面任何一处描边判断时，请同步更新本列表。
  final bool hairlineBorder;

  /// 弹窗进场动画（从中心轻微缩放 + 淡入，220 ms）。
  ///
  /// 默认 `false` = 所有既有客户皮肤行为不变；需要弹窗动效的客户皮肤单独打开。
  final bool dialogAnimation;

  /// 弹窗版式。默认 [KunjingAiDialogStyle.classic]（SDK 基线）；
  /// [KunjingAiDialogStyle.minimal] 是拍问的「左对齐大标题 + 右下纯文字按钮 + 无小字」样式。
  final KunjingAiDialogStyle dialogStyle;

  KunjingAiConfig copyWith({
    KunjingAiBrand? brand,
    KunjingAiGrid? grid,
    KunjingAiPalette? palette,
    KunjingAiChrome? chrome,
    bool? hairlineBorder,
    bool? dialogAnimation,
    KunjingAiDialogStyle? dialogStyle,
  }) {
    return KunjingAiConfig(
      brand: brand ?? this.brand,
      grid: grid ?? this.grid,
      palette: palette ?? this.palette,
      chrome: chrome ?? this.chrome,
      hairlineBorder: hairlineBorder ?? this.hairlineBorder,
      dialogAnimation: dialogAnimation ?? this.dialogAnimation,
      dialogStyle: dialogStyle ?? this.dialogStyle,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KunjingAiConfig &&
      other.brand == brand &&
      other.grid == grid &&
      other.palette == palette &&
      other.chrome == chrome &&
      other.hairlineBorder == hairlineBorder &&
      other.dialogAnimation == dialogAnimation &&
      other.dialogStyle == dialogStyle;

  @override
  int get hashCode => Object.hash(
      brand, grid, palette, chrome, hairlineBorder, dialogAnimation, dialogStyle);
}

/// 色板覆盖：10 个色（8 个基础色 + 弹窗主按钮的底色与字色）。
///
/// **为什么不让客户传整套 `ThemeData`**：六页里 300+ 处颜色 / 间距 / 圆角是原型
/// 1:1 的设计基线，塞进客户主题会把节奏一起打乱 —— 最后既不像原产品也不像
/// 客户的 App。这里只开「界面是深是浅」那七个决定性的值。
///
/// 字段分三档，客户按自己 App 的实际结构给：
///   * 底与面：[bg] 页面底、[card] 卡片面、[elevated] 弹窗 / 抽屉 / 浮层
///   * 分隔：[line] 描边（很多客户的深色界面没有分隔线，传 `Colors.transparent`）
///   * 文字三级：[t1] 主文、[t2] 次级、[t3] 弱化 / 占位
///
/// **不给的字段不会变成「透明」或「黑色」**，而是保持 SDK 设计基线 —— 所以
/// 只改主色的客户完全可以不传这个对象。
///
/// 胶囊 / 输入框 / 译文区那种「内凹」底默认由 [bg] 提亮 8% 派生；客户给了
/// [fill] 就直接用这个填充色（例如 awei ai 的 `#EDEDE3`）。
@immutable
class KunjingAiPalette {
  const KunjingAiPalette({
    this.accent,
    this.accentDeep,
    this.accentSoft,
    this.accentLine,
    this.bg,
    this.bgGradient,
    this.bgGradientStops,
    this.panel,
    this.panel2,
    this.card,
    this.card2,
    this.elevated,
    this.fill,
    this.line,
    this.line2,
    this.pillLine,
    this.t1,
    this.t2,
    this.t3,
    this.primaryBg,
    this.primaryFg,
    this.accentFg,
  });

  /// 主色。不传则走 `brand.accent` / SDK 默认主色。
  ///
  /// 需要「浅色黑主色、深色浅主色」这类跟主题反相的皮肤时用（译了么 12-25 改版）：
  /// 宿主按当前 themeMode 注入对应整套色板，浅/深各一份。
  final Color? accent;

  /// 主色压暗档（选中态、按下态）。不传由 [accent] 派生。
  final Color? accentDeep;

  /// 主色浅底（选中卡片、图标块）。不传由 [accent] 按 10% 透明度派生。
  final Color? accentSoft;

  /// 主色描边（选中卡片边、胶囊边）。不传由 [accent] 按 30% 透明度派生。
  final Color? accentLine;

  /// 页面底色（纯色）。配了 [bgGradient] 时它作为渐变不可用时的兜底色。
  final Color? bg;

  /// 页面背景渐变：从页面顶部到底部依次铺开（至少两个色）。
  ///
  /// 例如拍问的「墨绿 → 近黑」传 `[Color(0xFF1C3C31), Color(0xFF142B25), Color(0xFF0B0C0E)]`。
  /// null = 纯色 [bg]（SDK 默认行为，其它皮肤一个像素都不动）。
  final List<Color>? bgGradient;

  /// 渐变色标位置（0.0~1.0，长度须与 [bgGradient] 一致，递增）。
  ///
  /// 不传 = 颜色均匀铺开。用于「绿只在最顶上一小段、下面全是近黑」这类
  /// 非均匀渐变，例如 `[0.0, 0.06, 0.15, 0.22]`。
  final List<double>? bgGradientStops;

  /// 顶栏 / 底栏 / 抽屉面。不传时：给了 [bg] 则跟 [elevated]，否则沿用基线。
  final Color? panel;

  /// 胶囊 / 输入框 / 译文区等「内凹」填充底。不传时：给了 [bg] 按提亮 8% 派生，否则沿用基线。
  final Color? panel2;

  /// 卡片 / 列表行 / 输入区的面。
  final Color? card;

  /// 次级卡片面（首页 Hero 渐变下半、对话气泡等）。不传按 [card] 提亮 6% 派生。
  final Color? card2;

  /// 弹窗、底部抽屉、浮层的面。不传则按 [card] 提亮 6% 派生。
  final Color? elevated;

  /// 胶囊 / 输入框 / 译文区等「内凹」填充底。不传则按 [bg] 提亮 8% 派生。
  final Color? fill;

  /// 分隔线与描边。深色客户常常给 `Colors.transparent`（他们的界面靠留白分层）。
  final Color? line;

  /// 次级分隔线（浅一档的描边 / 虚线）。不传时：给了 [line] 沿用 [line]，否则沿用基线。
  final Color? line2;

  /// 语种胶囊专属描边。不传则沿用 [line]（或基线）。
  ///
  /// 用于「全站去掉描边、但语种栏仍要保留一圈框」的客户皮肤（拍问）。
  final Color? pillLine;

  /// 主文字。
  final Color? t1;

  /// 次级文字（说明、时间、单位）。
  final Color? t2;

  /// 弱化文字（占位符、未选中的图标）。
  final Color? t3;

  /// 弹窗右侧主按钮（「保存」「去资源包」「删除」「知道了」等）与翻译记录左滑删除胶囊的底色。
  /// 不传 = 沿用主色 accent。
  final Color? primaryBg;

  /// 弹窗右侧主按钮的文字色 + 历史左滑删除胶囊的垃圾桶图标色。不传 = 沿用 onAccent。
  final Color? primaryFg;

  /// accent 底主按钮（面对面「点击翻译」、文字翻译「翻译」）的文字色。
  ///
  /// 与 [primaryFg] 分开：弹窗主按钮是 `primaryBg` 底（awei 为黑底黄字），
  /// 而翻译主按钮是 `accent` 底（awei 为明黄底），两者前景不能共用。
  /// 不传 = 按 `accent` 对比度自动选黑/白（明黄底自动黑字）。
  final Color? accentFg;

  /// 一个字段都没给（等价于没配）。
  bool get isEmpty =>
      accent == null &&
      accentDeep == null &&
      accentSoft == null &&
      accentLine == null &&
      bg == null &&
      bgGradient == null &&
      bgGradientStops == null &&
      panel == null &&
      panel2 == null &&
      card == null &&
      card2 == null &&
      elevated == null &&
      fill == null &&
      line == null &&
      line2 == null &&
      pillLine == null &&
      t1 == null &&
      t2 == null &&
      t3 == null &&
      primaryBg == null &&
      primaryFg == null &&
      accentFg == null;

  KunjingAiPalette copyWith({
    Color? accent,
    Color? accentDeep,
    Color? accentSoft,
    Color? accentLine,
    Color? bg,
    List<Color>? bgGradient,
    List<double>? bgGradientStops,
    Color? panel,
    Color? panel2,
    Color? card,
    Color? card2,
    Color? elevated,
    Color? fill,
    Color? line,
    Color? line2,
    Color? pillLine,
    Color? t1,
    Color? t2,
    Color? t3,
    Color? primaryBg,
    Color? primaryFg,
    Color? accentFg,
  }) {
    return KunjingAiPalette(
      accent: accent ?? this.accent,
      accentDeep: accentDeep ?? this.accentDeep,
      accentSoft: accentSoft ?? this.accentSoft,
      accentLine: accentLine ?? this.accentLine,
      bg: bg ?? this.bg,
      bgGradient: bgGradient ?? this.bgGradient,
      bgGradientStops: bgGradientStops ?? this.bgGradientStops,
      panel: panel ?? this.panel,
      panel2: panel2 ?? this.panel2,
      card: card ?? this.card,
      card2: card2 ?? this.card2,
      elevated: elevated ?? this.elevated,
      fill: fill ?? this.fill,
      line: line ?? this.line,
      line2: line2 ?? this.line2,
      pillLine: pillLine ?? this.pillLine,
      t1: t1 ?? this.t1,
      t2: t2 ?? this.t2,
      t3: t3 ?? this.t3,
      primaryBg: primaryBg ?? this.primaryBg,
      primaryFg: primaryFg ?? this.primaryFg,
      accentFg: accentFg ?? this.accentFg,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KunjingAiPalette &&
      other.accent == accent &&
      other.accentDeep == accentDeep &&
      other.accentSoft == accentSoft &&
      other.accentLine == accentLine &&
      other.bg == bg &&
      listEquals(other.bgGradient, bgGradient) &&
      listEquals(other.bgGradientStops, bgGradientStops) &&
      other.panel == panel &&
      other.panel2 == panel2 &&
      other.card == card &&
      other.card2 == card2 &&
      other.elevated == elevated &&
      other.fill == fill &&
      other.line == line &&
      other.line2 == line2 &&
      other.pillLine == pillLine &&
      other.t1 == t1 &&
      other.t2 == t2 &&
      other.t3 == t3 &&
      other.primaryBg == primaryBg &&
      other.primaryFg == primaryFg &&
      other.accentFg == accentFg;

  @override
  int get hashCode => Object.hash(
      accent,
      accentDeep,
      accentSoft,
      accentLine,
      Object.hashAll(bgGradient ?? const []),
      Object.hashAll(bgGradientStops ?? const []),
      panel,
      panel2,
      card,
      card2,
      elevated,
      fill,
      line,
      line2,
      pillLine,
      t1,
      t2,
      t3,
      Object.hash(bg, primaryBg, primaryFg, accentFg));
}

/// 顶栏形态。
///
/// 决定「顶部那一条栏和它那 52px 留白」由谁负责：
///   * [normal]  —— SDK 画（现状）。栏底铺 [Palette.panel]、1px 分隔线、32×32
///     方块返回。这是译了么自家 App 的样子。
///   * [minimal] —— SDK 只画一根细箭头，透明底、无分隔线，留白改成状态栏高度 + 8。
///     客户 App 已经有标题栏、只想让返回键回到自己语境时用。
///   * [none]    —— **整条顶栏连同 52px 留白一起消失**，SDK 连顶部安全区都不管。
///     客户自己画 AppBar 的必选项（否则客户 AppBar 下面会多出一条空白）。
///
/// `none` 的代价写在这里：SDK 不再规避状态栏与刘海。语音两屏要全屏推时，客户
/// 得自己套 `SafeArea`（见方案 §2.3 第 4 步）—— 这也是为什么参数保持 8 个、
/// 不做「按屏覆盖」。
enum KunjingAiTopNav { normal, minimal, none }

/// 顶栏 / 外壳配置。
@immutable
class KunjingAiChrome {
  const KunjingAiChrome({this.topNav = KunjingAiTopNav.normal});

  final KunjingAiTopNav topNav;

  KunjingAiChrome copyWith({KunjingAiTopNav? topNav}) =>
      KunjingAiChrome(topNav: topNav ?? this.topNav);

  @override
  bool operator ==(Object other) => other is KunjingAiChrome && other.topNav == topNav;

  @override
  int get hashCode => topNav.hashCode;
}

/// 弹窗版式。
enum KunjingAiDialogStyle {
  /// SDK 设计基线：居中标题 + 双按钮胶囊 + 可选副标题。
  classic,

  /// 拍问样式：左对齐大标题、无小字、右下纯文字主色按钮、灰圆 X。
  minimal,
}
