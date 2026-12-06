import 'package:flutter/foundation.dart';

/// 平台支持判定。
///
/// **一期只支持 Android。** iOS 侧没有原生实现（`pubspec` 的
/// `plugin.platforms` 只声明了 `android`），四个通道 `kunjingai/system` /
/// `bg` / `mic` / `melo` 在 iOS 上一个都不存在 —— 客户把包加进 iOS 工程能编过，
/// 但一跑就是 `MissingPluginException`。
///
/// 所以这里不做「假装支持」，而是明确判定，并在三处挡住：
///   1. `KunjingAiEntryGrid` 整块置灰，点了弹「仅支持 Android」；
///   2. `AppNav.go` / `AppNav.back` 拦截 —— SDK 页面内所有按钮与返回都走它们；
///      客户**自己** `Navigator.push` 推页时拦不住（那是宿主的导航，我们不插手），
///      进来以后第一个按钮就会弹「仅支持 Android」；
///   3. `initialize()` 跳过原生装配（否则一启动就在通道上抛异常）。
///
/// 为什么不用 `Platform.isAndroid`（`dart:io`）：widget 测试跑在桌面，
/// `dart:io` 会判成 Windows，测试里永远进不了正常路径。改用
/// [defaultTargetPlatform]，它遵循 Flutter 的语义，测试可用
/// `debugDefaultTargetPlatformOverride` 模拟 iOS。
class KunjingAiPlatform {
  const KunjingAiPlatform._();

  /// 本期支持的平台名，写进 `diagnostics()` 与报错文案。
  static const supported = 'android';

  /// 当前宿主平台是否在支持范围内。
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 当前平台的可读名（写进诊断信息，便于客服判断「客户跑在什么环境」）。
  static String get name {
    if (kIsWeb) return 'web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      TargetPlatform.fuchsia => 'fuchsia',
    };
  }
}
