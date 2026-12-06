import 'package:flutter/foundation.dart';

/// 平台支持判定。
///
/// **Android 与 iOS 双平台。** iOS 自 M1 起有 `kunjingai/system` 的原生实现，
/// 文字 / 拍照翻译走 ML Kit 的 iOS pod（与安卓同一套 Dart 管线），开箱可用；
/// 语音两屏依赖 `kunjingai/mic` 与 `kunjingai/melo`，由 [voiceSupported] 单独把关。
///
/// 历史：M1 之前 iOS 侧四个通道一个都没有，这里直接判 false 并把整块宫格置灰，
/// 文案是「当前版本仅支持 Android」。那套判定的**副作用**比 bug 更糟 ——
/// 一个 iOS 包上写着「仅支持 Android」，审核必被质疑。现在改成按能力分档：
///
///   1. [isSupported] 决定「这个平台有没有原生实现」→ 没有就整体置灰；
///   2. [voiceSupported] 决定「语音两屏能不能进」→ 只有文字/拍照可用时，
///      点同传要给出「iOS 适配中」，而不是 `MissingPluginException` 闪退。
///
/// 为什么不用 `Platform.isAndroid`（`dart:io`）：widget 测试跑在桌面，
/// `dart:io` 会判成 Windows，测试里永远进不了正常路径。改用
/// [defaultTargetPlatform]，它遵循 Flutter 的语义，测试可用
/// `debugDefaultTargetPlatformOverride` 模拟 iOS。
class KunjingAiPlatform {
  const KunjingAiPlatform._();

  /// 本期支持的平台名，写进 `diagnostics()` 与报错文案。
  static const supported = 'android, ios';

  /// iOS 语音能力（同传 / 面对面）是否已就绪。
  ///
  /// iOS 的**文字**翻译与**拍照**翻译走的是 ML Kit 的 iOS pod，与安卓同一套
  /// Dart 管线，属于「原生通道之外」的能力 —— 一旦 [isSupported] 放开就能用。
  /// 但语音两屏还依赖 `kunjingai/mic`（录音路由）与 `kunjingai/melo`（TTS 引擎），
  /// 这两个通道的 Swift 实现完成前，进去只会抛 `MissingPluginException`。
  ///
  /// 所以单独留这个开关：M3/M4 完成后改成 `true`，语音两屏随之在 iOS 开放。
  /// **不要为了方便把它和 [isSupported] 合并** —— 那会让 iOS 用户点进去闪退。
  static const bool iosVoiceReady = false;

  /// 当前宿主平台是否在支持范围内（有原生实现）。
  ///
  /// iOS 自 M1 起有 `kunjingai/system` 的原生实现，故计入支持范围；
  /// 语音能力另有 [voiceSupported] 把关。
  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// 语音两屏（同传 / 面对面）在当前平台是否可用。
  ///
  /// 安卓一直可用；iOS 等 [iosVoiceReady]。
  static bool get voiceSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          (defaultTargetPlatform == TargetPlatform.iOS && iosVoiceReady));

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
