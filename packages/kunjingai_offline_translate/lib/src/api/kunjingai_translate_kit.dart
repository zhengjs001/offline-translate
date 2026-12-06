import 'kunjingai_config.dart';
import 'kunjingai_theme.dart';

/// SDK 门面。
///
/// 客户 App 里的最终形态是两处调用：
///
/// ```dart
/// // 1) 启动时（在任何 UI 之前）：初始化 + 配置品牌
/// await KunjingAiTranslateKit.initialize();
/// KunjingAiTranslateKit.configure(
///   brand: KunjingAiBrand(accent: const Color(0xFF2F6BE4)),
///   grid: const KunjingAiGrid(columns: 3, tileHeight: 88),
/// );
///
/// // 2) 首页放一个六宫格入口
/// const KunjingAiEntryGrid(),
/// ```
///
/// `configure()` 改完当场生效，不需要 setState —— 六页与六宫格都订阅了
/// [KunjingAiTheme.config]。
///
/// **当前进度**：`configure()` / 外观体系已就位；`initialize()` 与
/// `KunjingAiEntryGrid` 随引擎（`engine/`）和六页在 P0-③ 一起迁入，
/// 之前不导出，避免给客户一个空实现。
class KunjingAiTranslateKit {
  const KunjingAiTranslateKit._();

  /// SDK 版本号。客户上报问题时附上它，我们据此定位是哪一版。
  ///
  /// 与 `pubspec.yaml` 的 version 手工同步：SDK 不引入 build_runner，
  /// 一行常量换掉（#88 起会有单测断言两者一致）。
  static const String version = '0.1.0';

  /// 更新品牌 / 宫格配置，当场生效。
  ///
  /// 只传想改的那一项即可，未传的沿用上一次的值：
  /// ```dart
  /// KunjingAiTranslateKit.configure(brand: KunjingAiBrand(accent: Colors.teal));
  /// ```
  static void configure({KunjingAiBrand? brand, KunjingAiGrid? grid}) {
    KunjingAiTheme.apply(
      KunjingAiTheme.config.value.copyWith(brand: brand, grid: grid),
    );
  }

  /// 恢复默认外观（去掉客户品牌色）。
  static void resetAppearance() {
    KunjingAiTheme.apply(const KunjingAiConfig());
  }
}
