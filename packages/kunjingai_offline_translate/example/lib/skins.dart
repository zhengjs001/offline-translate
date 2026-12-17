import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

/// 几套「客户外观」样本 —— **demo 附加件，不是 SDK 的 API**。
///
/// 每套就是一份 `KunjingAiConfig` 常量：主色 + 7 个色板值 + 顶栏形态。
/// 客户接入时抄自己那一套即可；这里写成常量而不是取色面板，是因为
/// 「客户到底长什么样」是已知量，不该让人现场拖滑块去猜。
///
/// 之所以要有这个文件：SDK 默认是译了么的浅色绿，客户（VUB、追豆）都是
/// 纯黑界面，awei 是浅灰底 + 明黄按钮 —— 不给样本，谈外观时只能靠嘴描述
/// 「把底改成黑的 / 按钮改成黄的」。
@immutable
class DemoSkin {
  const DemoSkin({
    required this.name,
    required this.note,
    required this.config,
    required this.dark,
  });

  /// 弹窗里显示的名字。
  final String name;

  /// 一句话说明长什么样（也是对外沟通时的口述稿）。
  final String note;

  /// 整套 SDK 外观。
  final KunjingAiConfig config;

  /// 宿主壳自己的深浅色。只换 SDK 不换壳，会出现「SDK 是黑的、容器还是白的」
  /// 的假象 —— 那样看不出客户 App 里的真实观感。
  final bool dark;

  /// 主色。皮肤没配时落到设计基线绿（与 `Palette` 同口径）。
  Color get accent => config.brand.accent ?? const Color(0xFF2AA88F);
}

/// 四套样本。顺序即弹窗里的顺序，第一项是启动默认。
const demoSkins = <DemoSkin>[
  DemoSkin(
    name: 'SDK 默认',
    note: '译了么基线：浅色、2 列、SDK 自己画顶栏（什么都不配的样子）',
    config: KunjingAiConfig(),
    dark: false,
  ),
  DemoSkin(
    name: 'VUB AI',
    note: '纯黑底 + iOS 蓝，没有分隔线，顶栏只留一根细箭头',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF0A84FF),
        brightness: Brightness.dark,
      ),
      // 只给 5 个值：elevated 由 card 提亮 6% 派生，line2 跟 line 同色，
      // panel / panel2 由 bg 派生 —— 客户不需要知道这一层。
      palette: KunjingAiPalette(
        bg: Color(0xFF000000),
        card: Color(0xFF1C1C1E),
        line: Color(0x00000000),
        t1: Color(0xFFFFFFFF),
        t2: Color(0xFF8E8E93),
        t3: Color(0xFF48484A),
      ),
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
    ),
    dark: true,
  ),
  DemoSkin(
    name: '追豆 padu',
    note: '纯黑底 + 浅钢蓝，弹窗比卡片亮一档（elevated 单独给）',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF68A6C5),
        brightness: Brightness.dark,
      ),
      palette: KunjingAiPalette(
        bg: Color(0xFF000000),// 页面底色、滚动区背景
        card: Color(0xFF191A1D),// 卡片、面板、输入框底
        // 追豆的底部抽屉 / 弹窗比卡片亮一档，正是 elevated 存在的理由：
        // 不给它时按 card 派生，纯黑页面上抽屉会「黑的贴黑」。
        elevated: Color(0xFF202024), // 弹窗 / 底部抽屉 / 浮层（不传 = 按 card 提亮 6% 派生）
        line: Color(0x00000000),// 描边与分隔线（深色客户常给 Colors.transparent）
        t1: Color(0xFFFFFFFF),// 主文字
        t2: Color(0xFFA4A4A6),// 次级文字：译文、时间戳、说明、未选中态
        t3: Color(0xFF6E6E70), // 占位符、禁用态、弱提示
      ),
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
    ),
    dark: true,
  ),
  // 参考 awei ai 登录页稿配色：浅灰底、白输入框/卡片、明黄主按钮 + 黑字。
  // 黄色很亮，`Palette.onAccent` 的对比度判据（白字 < 2.8）会自动选深字，
  // 不用也不该另外写死「按钮文字颜色」。
  DemoSkin(
    name: 'awei ai',
    note: '浅灰底 + 明黄按钮黑字，白卡片/输入框（参考登录页稿）',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFFFFF100),
        brightness: Brightness.light,
      ),
      palette: KunjingAiPalette(
        bg: Color(0xFFF4F5F7), // 页面底色：浅灰（取自稿子 #F4F5F7）
        card: Color(0xFFFFFFFF), // 卡片 / 输入框 / 次要按钮：白
        fill: Color(0xFFEDEDE3), // 胶囊 / 输入框 / 译文区填充底（稿子 #EDEDE3）
        line: Color(0xFFE3E5E9), // 很淡的分隔线
        t1: Color(0xFF1A1A1A), // 主文字：近黑
        t2: Color(0xFF6B6E76), // 次级文字
        t3: Color(0xFFA0A3AA), // 占位符
      ),
      // 面对面底部两枚大按钮不要描边（awei 稿是白卡片 + 浅灰底，无边框）
      faceMicBorder: false,
      // 头部统一用页面背景色：用既有 minimal 顶栏（透明底 + 细箭头 + 无分隔线）
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
    ),
    dark: false,
  ),
];

/// 当前生效的客户外观。
///
/// 用 `ValueNotifier` 是为了让 **demo 壳**（AppBar / 页面底色）跟着换肤；
/// SDK 六页那边由 `KunjingAiTheme.config` 自己的广播负责，两条线各管各的。
final ValueNotifier<DemoSkin> currentSkin =
    ValueNotifier<DemoSkin>(demoSkins.first);

/// 换肤：**整体替换**，不是 `configure()` 叠加。
///
/// `configure()` 内部是 `copyWith`，而 `copyWith` 的 null 语义是「沿用上一次」——
/// 从 VUB 切回「SDK 默认」时，上一套的 7 个色板会原样残留，界面还是黑的。
/// 切皮肤必须走 `KunjingAiTheme.apply` 全量替换。
void useSkin(DemoSkin skin) {
  KunjingAiTheme.apply(skin.config);
  currentSkin.value = skin;
}
