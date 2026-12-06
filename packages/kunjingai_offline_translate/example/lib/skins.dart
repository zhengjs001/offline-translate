import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

/// 三套「客户外观」样本 —— **demo 附加件，不是 SDK 的 API**。
///
/// 每套就是一份 `KunjingAiConfig` 常量：主色 + 7 个色板值 + 顶栏形态。
/// 客户接入时抄自己那一套即可；这里写成常量而不是取色面板，是因为
/// 「客户到底长什么样」是已知量，不该让人现场拖滑块去猜。
///
/// 之所以要有这个文件：SDK 默认是译了么的浅色绿，客户（VUB、追豆）都是
/// 纯黑界面 —— 不给样本，谈外观时只能靠嘴描述「把底改成黑的」。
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

/// 三套样本。顺序即弹窗里的顺序，第一项是启动默认。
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
        bg: Color(0xFF000000),
        card: Color(0xFF191A1D),
        // 追豆的底部抽屉 / 弹窗比卡片亮一档，正是 elevated 存在的理由：
        // 不给它时按 card 派生，纯黑页面上抽屉会「黑的贴黑」。
        elevated: Color(0xFF202024),
        line: Color(0x00000000),
        t1: Color(0xFFFFFFFF),
        t2: Color(0xFFA4A4A6),
        t3: Color(0xFF6E6E70),
      ),
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
    ),
    dark: true,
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
