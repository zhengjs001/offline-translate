import 'package:flutter/foundation.dart';

/// 平台支持判定。
///
/// **Android 与 iOS 双平台。** iOS 自 M1 起有 `kunjingai/system` 的原生实现，
/// 文字 / 拍照翻译走 ML Kit 的 iOS pod（与安卓同一套 Dart 管线），开箱可用；
/// 语音两屏不依赖任何原生通道（ASR / TTS 都是 Dart + flutter_onnxruntime，
/// 录音走 record），仍由 [voiceSupported] 单独把关，方便宿主按需关掉。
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

  /// 测试专用平台覆盖：设 true/false 强制按 iOS / Android 判定。
  ///
  /// 之所以不用 Flutter 的 `debugDefaultTargetPlatformOverride`：那个全局量在
  /// 每个 test 结束由 framework 校验必须复位，tearDown 晚于校验点会误报
  /// 「debug variable was changed」。SDK 自己的静态量没有这条约束（同 SystemTts）。
  @visibleForTesting
  static bool? debugIsIOS;

  /// 是否 iOS（资源门控剔除 tts、资源页隐藏 TTS 卡片都读这里）。
  static bool get isIOS => debugIsIOS ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);

  /// iOS 语音能力（同传 / 面对面）是否已就绪。
  ///
  /// **2026-12-07 置为 `true`**，依据是原来挡路的两件事都不成立了：
  ///
  /// * TTS 不再依赖 sherpa 原生桥。`kunjingai/melo` 通道已随 MeloTTS 一并删除
  ///   （中文走 `KokoroTtsEngine`，纯 Dart + `flutter_onnxruntime`），而 ORT 在 iOS 上
  ///   早就通了 —— ASR 用的就是同一个包、同一套链接，20 轮实测跑过。
  /// * 录音**不需要** `kunjingai/mic`。`record_darwin` 2.0.0 已经接管
  ///   `AVAudioSession`（setCategory / setActive / 打断通知 / 采样率），自己再
  ///   实现一份只会把会话互相置 inactive，表现是「录着录着没声音」。所以 iOS 上
  ///   这个通道**故意不注册**，是设计而不是欠账 —— 别拿「通道没注册」当没做完。
  ///
  /// 进入后仍会按机型内存（`KokoroTtsEngine.minRamMb`）与模型是否已下载给提示，
  /// 不会硬跑。
  static const bool iosVoiceReady = true;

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
