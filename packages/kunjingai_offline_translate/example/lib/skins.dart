import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

/// 几套「客户外观」样本 —— **demo 附加件，不是 SDK 的 API**。
///
/// 每套就是一份 `KunjingAiConfig` 常量：主色 + 10 个色板值 + 顶栏形态 + 常规描边开关。
/// **每套的色板 10 个字段都显式写全**（客户照抄不用猜派生值）。
/// 客户接入时抄自己那一套即可；这里写成常量而不是取色面板，是因为
/// 「客户到底长什么样」是已知量，不该让人现场拖滑块去猜。
///
/// `KunjingAiConfig` 全部参数（皮肤没写的 = SDK 默认，下面逐套都有注明）：
///   · `brand.accent`     主色（按钮 / 选中态 / 进度条 / 强调文字）
///   · `brand.fontScale`  字号刻度（默认 1.0）
///   · `brand.brightness` 强制深浅色（默认 null = 跟随系统）
///   · `grid`             首页六宫格布局（默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22）
///   · `palette`          色板 10 色：bg 页面底、card 卡片面、elevated 弹窗/抽屉/浮层、
///                        fill 胶囊/输入框/译文区填充底、line 描边与分隔线、
///                        t1/t2/t3 主/次/弱文字、primaryBg/primaryFg 弹窗右侧主按钮
///                        与历史左滑删除胶囊的底色/字色
///   · `chrome.topNav`    顶栏形态（normal 自绘带返回方块 / minimal 透明仅细箭头 / none 不画顶栏）
///   · `hairlineBorder`   常规 1px 细描边总开关（默认 true）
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

/// 五套样本。顺序即弹窗里的顺序，第一项是启动默认。
const demoSkins = <DemoSkin>[
  DemoSkin(
    name: 'SDK 默认',
    note: '译了么基线：浅色、2 列、SDK 自己画顶栏（什么都不配的样子）',
    // 一个参数都不传 = 全部走 SDK 默认，具体是：
    //   · brand.accent 默认 #2AA88F（译了么绿）、fontScale 1.0、brightness null（跟随系统）
    //   · grid 默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22
    //   · palette 默认基线 10 色（浅色）：bg #F5F6F8、card #FFFFFF、elevated #EEF0F3、
    //     fill #EEF0F3、line #E4E7EC、t1 #1A1D21、t2 #5B616B、t3 #8A9099、
    //     primaryBg #2AA88F、primaryFg #FFFFFF（深色系统下自动换暗色基线）
    //   · chrome.topNav 默认 normal（SDK 自绘顶栏，带返回方块与底边）
    //   · hairlineBorder 默认 true（全站常规 1px 细描边都画）
    config: KunjingAiConfig(),
    dark: false,
  ),
  DemoSkin(
    name: 'VUB AI',
    note: '纯黑底 + iOS 蓝，没有分隔线，顶栏只留一根细箭头',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF0A84FF), // 主色：iOS 蓝
        brightness: Brightness.dark, // 强制深色（不跟随系统）
        // fontScale 未传 = 默认 1.0（不缩放字号）
      ),
      // grid 未传 = 默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22
      // VUB 没单独定的色 = SDK 派生默认值，这里按实际值补齐写全（外观与派生一致）。
      palette: KunjingAiPalette(
        bg: Color(0xFF000000), // 页面底色：纯黑（滚动区同色）
        card: Color(0xFF1C1C1E), // 卡片面：历史 / 首页格 / 气泡 / 资源包等
        elevated: Color(0xFF2A2A2C), // 弹窗 / 抽屉 / 浮层（原派生：card 提亮 6%）
        fill: Color(0xFF141414), // 胶囊 / 输入框 / 译文区填充底（原派生：bg 提亮 8%）
        line: Color(0x00000000), // 无描边、无分隔线（line2 跟同色）
        t1: Color(0xFFFFFFFF), // 主文字
        t2: Color(0xFF8E8E93), // 次级文字：译文、时间戳、说明、未选中态
        t3: Color(0xFF48484A), // 占位符、禁用态、弱提示
        primaryBg: Color(0xFF0A84FF), // 弹窗右侧主按钮 + 历史左滑删除胶囊底色（默认跟随主色）
        primaryFg: Color(0xFFFFFFFF), // 弹窗右侧主按钮文字 + 左滑删除垃圾桶图标色（默认白字）
      ),
      // 顶栏用 minimal：透明底 + 细箭头 + 无分隔线（不画返回方块与底边）
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
      // hairlineBorder 未传 = 默认 true；line 是透明色所以这些描边实际不可见
    ),
    dark: true,
  ),
  DemoSkin(
    name: '追豆 padu',
    note: '纯黑底 + 浅钢蓝，弹窗比卡片亮一档（elevated 单独给）',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF68A6C5), // 主色：浅钢蓝
        brightness: Brightness.dark, // 强制深色（不跟随系统）
        // fontScale 未传 = 默认 1.0（不缩放字号）
      ),
      // grid 未传 = 默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22
      // 色板 10 个字段写全；追豆没单独定的色按 SDK 派生默认值补齐（外观与派生一致）。
      palette: KunjingAiPalette(
        bg: Color(0xFF000000), // 页面底色、滚动区背景：纯黑
        card: Color(0xFF191A1D), // 卡片面：历史 / 首页格 / 气泡 / 资源包等
        // 追豆的底部抽屉 / 弹窗比卡片亮一档，正是 elevated 存在的理由：
        // 不给它时按 card 提亮 6% 派生（#2A2A2C），纯黑页面上抽屉会「黑的贴黑」。
        elevated: Color(0xFF202024), // 弹窗 / 底部抽屉 / 浮层
        fill: Color(0xFF141414), // 胶囊 / 输入框 / 译文区填充底（原派生：bg 提亮 8%）
        line: Color(0x00000000), // 无描边、无分隔线（line2 跟同色）
        t1: Color(0xFFFFFFFF), // 主文字
        t2: Color(0xFFA4A4A6), // 次级文字：译文、时间戳、说明、未选中态
        t3: Color(0xFF6E6E70), // 占位符、禁用态、弱提示
        primaryBg: Color(0xFF68A6C5), // 弹窗右侧主按钮 + 历史左滑删除胶囊底色（默认跟随主色）
        primaryFg: Color(0xFF111111), // 弹窗右侧主按钮文字 + 左滑删除垃圾桶图标色 = 深字（白字对比度 2.76 < 2.8，不达标）
      ),
      // 顶栏用 minimal：透明底 + 细箭头 + 无分隔线（不画返回方块与底边）
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
      // hairlineBorder 未传 = 默认 true；line 是透明色所以这些描边实际不可见
    ),
    dark: true,
  ),
  // 参考 awei ai 登录页稿配色：浅灰底、白卡片、浅黄灰填充的输入框/胶囊、明黄主按钮 + 黑字。
  // 翻译主按钮走 accentFg（awei 指定白字），弹窗主按钮走 primaryFg（黑底黄字）。
  DemoSkin(
    name: 'awei ai',
    note: '浅灰底 + 明黄按钮黑字，白卡片/输入框（参考登录页稿）',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFFFFF100), // 主色：明黄（取自稿子 #FFF100）；按钮前景由 onAccent 对比度判据选黑字
        brightness: Brightness.light, // 强制浅色（不跟随系统）
        // fontScale 未传 = 默认 1.0（不缩放字号）
      ),
      // grid 未传 = 默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22
      // 色板 10 个字段写全；补出的 elevated 是原派生值（card 白提亮 6% = 仍是白）。
      palette: KunjingAiPalette(
        bg: Color(0xFFF4F5F7), // 页面底色：浅灰（取自稿子 #F4F5F7）
        card: Color(0xFFFFFFFF), // 卡片面：白（历史 / 首页格 / 面对面气泡与浮层 / 资源包等）
        elevated: Color(0xFFFFFFFF), // 弹窗 / 抽屉 / 浮层（原派生：card 提亮 6%）
        fill: Color(0xFFEDEDE3), // 胶囊 / 输入框 / 译文区填充底（稿子 #EDEDE3）
        // 描边 / 分隔线出现在：
        //   · 弹窗（ProtoDialog）：弹窗卡片描边、次按钮描边、选项列表行间分隔线、语种弹窗与搜索框描边
        //   · 首页：蓝牙 hero 卡与 38×38 图标圈描边、六宫格卡片描边
        //   · 资源包页：资源卡片 / 格子 / 次按钮描边
        //   · 历史页：记录卡内 Divider、多选删除栏顶边、顶栏底边；历史详情：标签 pill、内容卡、气泡、拍照对照图边框
        //   · 通用：区块标题右侧横线（SecHeader）、译文气泡（ChatBubble）描边
        //   · 拍译页：取景框与次按钮描边；自检页：卡片、行分隔线、次按钮描边
        // awei 已关 hairlineBorder 且顶栏用 minimal：面对面麦克风 / 录音浮层 / 气泡、语种胶囊、无音频态播放圆钮、
        // 文字页输入框与次按钮、normal 顶栏返回方块这些地方不画。
        // 显式给 line 时 line2 自动跟同色（虚线标签 _DashedTag、自检页次按钮等）。
        line: Color(0xFFE3E5E9),
        t1: Color(0xFF1A1A1A), // 主文字：近黑
        t2: Color(0xFF6B6E76), // 次级文字
        t3: Color(0xFFA0A3AA), // 占位符
        // 弹窗主按钮（右侧按钮）与翻译记录左滑删除胶囊共用这一组色：
        //   · 所有 ProtoDialog 弹窗的右侧主按钮（okText，全 App 弹窗）：
        //       「是否保存记录？」→保存、「确定要删除这条数据吗？」→删除、「全部下载完成」→知道了、
        //       「翻译模型未就绪」→去资源包、进页拦截弹窗→去资源包、「翻译模型已升级」→去下载、
        //       「相机权限未开启」→去设置、「需要下载语音包」→去下载
        //     （弹窗左侧次按钮 / 遮罩 / 右上角 X / 选项行不在这里）
        //   · 翻译记录列表左滑露出的删除胶囊（底色 primaryBg、垃圾桶图标 primaryFg）
        primaryBg: Color(0xFF111111),
        primaryFg: Color(0xFFFFF100), // 仅弹窗主按钮 / 翻译记录左滑删除胶囊（黑底黄字）
        accentFg: Color(0xFFFFFFFF), // 翻译主按钮（面对面「点击翻译」、文字翻译「翻译」）：按客户要求用白字
      ),
      // 关掉「常规 1px 描边」总开关（awei 稿是白卡片 + 浅灰底，无边框）。
      // 不只面对面两枚大按钮：还包括录音浮层卡片、对话气泡、语种栏两枚语种胶囊
      // （语言列表）、无音频态播放圆钮、文字翻译输入/输出框与次按钮、normal 顶栏返回方块。
      // 完整清单见 KunjingAiConfig.hairlineBorder 的文档注释。
      hairlineBorder: false,
      // 头部统一用页面背景色：用既有 minimal 顶栏（透明底 + 细箭头 + 无分隔线，不画返回方块与底边）
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
    ),
    dark: false,
  ),
  // 拍问：顶部一抹暗绿（#114638）在 15% 高度内迅速收成近黑（#080A0A），
  // 其余 80% 屏幕都是近黑 + 薄荷绿主色 #66D4AF；无描边，弹窗带进场缩放动画。
  DemoSkin(
    name: '拍问',
    note: '顶部暗绿一闪 + 大面积近黑 + 薄荷绿主色，无描边，弹窗进场动画',
    config: KunjingAiConfig(
      brand: KunjingAiBrand(
        accent: Color(0xFF66D4AF), // 主色：薄荷绿（稿中播放圆钮 / 语种胶囊描边）
        brightness: Brightness.dark, // 强制深色（不跟随系统）
        // fontScale 未传 = 默认 1.0（不缩放字号）
      ),
      // grid 未传 = 默认 2 列 / 卡高 99.5 / 间距 14 / 圆角 22
      // 色板 10 个字段写全，取自稿子截图采样值；其余派生值保持 SDK 规则。
      palette: KunjingAiPalette(
        bg: Color(0xFF080A0A), // 兜底底色（渐变不可用时的近黑）
        // 页面背景渐变：逐行采样自新稿，暗绿只在顶部很短一段，往下迅速收成近黑。
        bgGradient: [
          Color(0xFF114638), // 0%   顶部暗绿
          Color(0xFF0D2D24), // 6%   迅速压暗
          Color(0xFF09100E), // 15%  只剩一点绿调
          Color(0xFF080A0A), // 22%  起到底：近黑
        ],
        bgGradientStops: [0.0, 0.06, 0.15, 0.22],
        card: Color(0xFF1C2023), // 卡片面：面对面底部两枚麦克风胶囊的深灰
        elevated: Color(0xFF1F2528), // 弹窗 / 抽屉 / 浮层：比卡片亮一档
        fill: Color(0xFF17302A), // 语种胶囊 / 输入框 / 译文区填充底：墨绿
        // 描边 + 分隔线全透明，line2 自动跟着同色（语种胶囊、输入框、译文框、按钮、
        // 弹窗、资源页卡片与分隔线一并去掉 1px 描边），只留底色与薄荷绿主色。
        line: Color(0x00000000),
        // 语种胶囊单独加回薄荷绿细框（全站其它描边仍全透明）
        pillLine: Color(0xFF66D4AF),
        t1: Color(0xFFFFFFFF), // 主文字：纯白（标题 / 胶囊 / 计时）
        t2: Color(0xFFB8C5C0), // 次级文字：说明 / 时间 / 未选中
        t3: Color(0xFF7A8883), // 占位符、禁用态、弱提示
        primaryBg: Color(0xFF66D4AF), // 弹窗主按钮 + 历史左滑删除胶囊：薄荷绿底
        // 薄荷绿上的白字对比度约 1.8（< 2.8，不达标）→ 用深字（与追豆同一判据）；
        // 稿里的白色播放三角是听译录音条写死的白色图标，不走 onAccent。
        primaryFg: Color(0xFFFFFFFF), // 弹窗主按钮 / 历史左滑删除胶囊：薄荷绿底白字
        accentFg: Color(0xFFFFFFFF), // 翻译主按钮（面对面「点击翻译」、文字翻译「翻译」）：薄荷绿底白字
      ),
      // 顶栏用 minimal：透明底 + 细箭头（稿子顶栏就是叠在墨绿渐变上的）
      chrome: KunjingAiChrome(topNav: KunjingAiTopNav.minimal),
      // hairlineBorder 保持默认 true 也不影响：line 已是全透明，所有常规描边一并消失
      dialogAnimation: true, // 仅拍问开启弹窗进出场动画
      dialogStyle: KunjingAiDialogStyle.minimal, // 仅拍问：左对齐大标题、无小字、右下纯文字按钮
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
/// 从 VUB 切回「SDK 默认」时，上一套的 10 个色板会原样残留，界面还是黑的。
/// 切皮肤必须走 `KunjingAiTheme.apply` 全量替换。
void useSkin(DemoSkin skin) {
  KunjingAiTheme.apply(skin.config);
  currentSkin.value = skin;
}
