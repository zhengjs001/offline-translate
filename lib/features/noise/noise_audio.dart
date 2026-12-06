import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show debugPrint;

/// W12 白噪音播放服务。
///
/// 用抽象层隔离 audioplayers：真机走 AudioPlayersNoiseAudio，
/// 无音频设备的测试环境也不会因 MethodChannel 缺失而中断 UI 状态机。
abstract class NoiseAudio {
  void play(String scene);
  void stop();
  void dispose();
}

class AudioPlayersNoiseAudio implements NoiseAudio {
  AudioPlayer? _player;

  /// 懒初始化：仅在首次播放才触碰平台通道。
  /// 未播放的 UI / golden 测试因此不依赖 audioplayers 原生实现。
  AudioPlayer get _ensurePlayer => _player ??= AudioPlayer();

  @override
  void play(String scene) {
    // fire-and-forget：测试环境缺平台实现时静默降级，不影响 UI 状态机。
    final player = _ensurePlayer;
    player.setReleaseMode(ReleaseMode.loop).catchError(_report);
    player.play(_assetOf(scene)).catchError(_report);
  }

  /// 场景音在 flutter_assets 里的相对路径。
  ///
  /// **不要写 `assets/audio/x.ogg`**：audioplayers 的 `AudioCache.prefix` 默认
  /// 就是 `'assets/'`，`AssetSource` 会拼成 `<prefix><path>` —— 再带一个 `assets/`
  /// 就成了 `assets/assets/audio/x.ogg`，bundle 里根本没有这个 key。
  ///
  /// 这个坑真实踩过：读不到 → `play()` 抛错 → 被下面的 catchError 吞掉 →
  /// 界面照常显示「正在播放」，但一点声音都没有。所以另有一条用例
  /// （`test/noise_asset_test.dart`）直接用 `rootBundle` 按这个 key 读文件。
  ///
  /// 从 SDK 搬过来时路径是 `packages/kunjingai_offline_translate/assets/audio/x.ogg`
  /// （包内资源必须带包前缀），搬到宿主后就只剩 `audio/x.ogg` 了。
  static AssetSource _assetOf(String scene) => AssetSource('audio/$scene.ogg');

  /// 播放失败不往上抛（UI 不该因为一台没有音频输出的设备崩掉），
  /// 但**不能完全静默** —— 之前的「没声音也不报错」就是因为连一行日志都没有。
  /// `debugPrint` 在 release 会被裁掉，不影响线上。
  static void _report(Object e) => debugPrint('[noise] 播放失败: $e');

  @override
  void stop() {
    _player?.stop().catchError(_report);
  }

  @override
  void dispose() {
    _player?.dispose();
  }
}

/// 测试用静默实现：只记录调用，不触发平台通道。
class RecordingNoiseAudio implements NoiseAudio {
  final List<String> played = [];
  int stopCount = 0;
  bool disposed = false;

  @override
  void play(String scene) => played.add(scene);

  @override
  void stop() => stopCount++;

  @override
  void dispose() => disposed = true;
}
