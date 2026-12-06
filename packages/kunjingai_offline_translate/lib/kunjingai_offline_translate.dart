/// 昆靖 AI 离线翻译 SDK —— 客户 App 的唯一 import 入口。
///
/// ```dart
/// import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
/// ```
///
/// 对外只暴露三类东西：
///   * 配置：`KunjingAiBrand` / `KunjingAiGrid` / `KunjingAiConfig` / `KunjingAiTheme`
///   * 门面：`KunjingAiTranslateKit.initialize / wrap / configure / resetAppearance`
///   * 进出：`KunjingAiRouter.open / back / close / clearHistory / clearResources`
///   * UI：`KunjingAiEntryGrid`（六宫格）+ 13 个 `KunjingAi*Page` 页面别名
///
/// 页面一律以 `KunjingAi*Page` 别名导出（见 `src/api/pages.dart`），不用包内的
/// 无前缀类名 —— `ContactPage` / `HomePage` 这种名字在客户 App 里太容易撞车。
///
/// 页面内部的 engine / core / 共享件 **一律不导出**：客户拿不到我们的实现细节，
/// 也就不会有人依赖内部类型；后续我们重构不会破坏客户的编译。
library;

export 'src/api/kunjingai_config.dart';
export 'src/api/kunjingai_platform.dart';
export 'src/api/kunjingai_router.dart';
export 'src/api/kunjingai_theme.dart';
export 'src/api/kunjingai_translate_kit.dart';
// 硬件解耦端口（决策 20）：客户要接耳机/眼镜就实现它，不接则六页按「无外设」跑。
// 这是「内部实现不导出」的唯一例外 —— 端口本身就是对外契约，不导出等于
// 「文档说能注入、代码里做不到」。
export 'src/core/device_port.dart' show DevicePort;
// 13 屏页面别名：客户「自己画首页、只 push 页面」时要用（写法三）
export 'src/api/pages.dart';
// 入口组件：客户 App 里最省事的那条路（六宫格，自带跳转）
export 'src/features/home/entry_grid.dart' show KunjingAiEntryGrid;
