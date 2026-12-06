import 'package:audioplayers/audioplayers.dart';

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
    player.setReleaseMode(ReleaseMode.loop).catchError((_) {});
    player.play(AssetSource('packages/kunjingai_offline_translate/assets/audio/$scene.ogg')).catchError((_) {});
  }

  @override
  void stop() {
    _player?.stop().catchError((_) {});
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
