import 'package:flutter/material.dart';

import 'kunjingai_config.dart';

/// 配置广播。
///
/// 为什么用**全局 ValueNotifier** 而不是 InheritedWidget：
/// 客户调 `KunjingAiTranslateKit.configure()` 的地方多半在 `main()`、某个设置页、
/// 或者干脆在收到远端下发配置的回调里 —— 那一刻六页可能已经被 push 到
/// Navigator 的任意层级。InheritedWidget 只能沿树往下传，管不到「已经在该
/// 子树之外被 push 出来的路由」；全局 notifier 才能保证改完立刻生效。
///
/// 六页内部统一用 [KunjingAiThemeBuilder] 订阅（或用 [config] 自己加监听），
/// 因此客户**不需要在宿主侧调用 setState**。这也是 07 §6.1 那条约定的实现。
class KunjingAiTheme {
  const KunjingAiTheme._();

  /// 当前生效配置。客户不需要直接读它，六页内部用 [KunjingAiThemeBuilder]。
  static final ValueNotifier<KunjingAiConfig> config =
      ValueNotifier<KunjingAiConfig>(const KunjingAiConfig());

  /// 整体替换配置（`configure()` 走的也是这里）。
  static void apply(KunjingAiConfig next) {
    if (config.value == next) return;
    config.value = next;
  }

  /// 取当前品牌色（已回落到默认色）。
  ///
  /// 客户没设 accent 时返回 SDK 默认主色；设了就用客户的。
  static Color accent(BuildContext context) {
    return config.value.brand.accent ?? Theme.of(context).colorScheme.primary;
  }

  /// 字号刻度，未配置时为 1.0。
  static double get fontScale => config.value.brand.fontScale;

  /// 把设计基线的字号乘上客户刻度（保留最小可读下限，避免 0.8 时看不清）。
  static double scale(double base) => (base * fontScale).clamp(base * 0.8, base * 1.5);
}

/// 订阅配置变化并重建。
///
/// 用法（六页内部）：
/// ```dart
/// Widget build(BuildContext context) => KunjingAiThemeBuilder(
///       builder: (context, cfg) => ColoredBox(
///         color: cfg.brand.accent ?? defaultBg,
///         child: ...,
///       ),
///     );
/// ```
///
/// 只重建 builder 返回的子树，不会重建整页 —— 客户在设置页拖动取色器时，
/// 六页的滚动位置、录音状态都不会被重置。
class KunjingAiThemeBuilder extends StatelessWidget {
  const KunjingAiThemeBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, KunjingAiConfig config) builder;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<KunjingAiConfig>(
      valueListenable: KunjingAiTheme.config,
      builder: (context, cfg, _) => builder(context, cfg),
    );
  }
}
