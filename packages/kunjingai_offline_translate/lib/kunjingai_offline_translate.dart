/// 昆靖 AI 离线翻译 SDK —— 客户 App 的唯一 import 入口。
///
/// ```dart
/// import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';
/// ```
///
/// 对外只暴露三类东西：
///   * 配置：`KunjingAiBrand` / `KunjingAiGrid` / `KunjingAiConfig`
///   * 门面：`KunjingAiTranslateKit.configure(...)`
///   * 入口组件与六页（P0-③ 迁入后导出）
///
/// 六页内部的 engine / core / widgets **一律不导出**：客户拿不到我们的实现
/// 细节，也就不会有人依赖内部类型；后续我们重构不会破坏客户的编译。
library;

export 'src/api/kunjingai_config.dart';
export 'src/api/kunjingai_theme.dart';
export 'src/api/kunjingai_translate_kit.dart';
// 入口组件：客户 App 里唯一需要摆的 UI（六宫格）
export 'src/features/home/entry_grid.dart' show KunjingAiEntryGrid;
