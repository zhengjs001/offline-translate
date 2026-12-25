import 'dart:async';

import 'package:flutter/widgets.dart';

import 'noise_audio.dart';

/// 白噪音播放状态机（App 级）。
///
/// 12-25 改版前状态挂在 `NoisePage` 的 State 上：切 Tab（页面被 replace）就
/// 整页 dispose、音频停掉、定时清零。改版后提升到 App 级 ——
///   * 切 Tab 播放不中断，回到白噪音页状态栏与卡片高亮保持当前播放态；
///   * 进听译 / 面对面 / 文字翻译，或 TTS 开始播报时自动暂停，离开后恢复；
///   * 定时关闭展示「将在 HH:MM 后自动关闭」（当前时间 + 所选分钟）。
class NoiseController extends ChangeNotifier {
  NoiseController({NoiseAudio? audio}) : _audio = audio ?? AudioPlayersNoiseAudio();

  final NoiseAudio _audio;

  static const String initialScene = 'rain';
  static const int initialTimer = 15;

  String _scene = initialScene;
  int _timerMinutes = initialTimer;
  bool _playing = false;

  /// 被「进翻译页 / TTS 播报」策略暂停：离开后自动恢复；用户手动停止则清掉。
  bool _pausedByPolicy = false;

  bool _inSpeechRoute = false;
  bool _ttsBusy = false;

  DateTime? _deadline;
  Timer? _closeTimer;

  String get scene => _scene;
  int get timerMinutes => _timerMinutes;
  bool get playing => _playing;
  bool get pausedByPolicy => _pausedByPolicy;

  /// 自动关闭时刻（仅播放中且选了定时才有值）。
  DateTime? get autoCloseAt => _playing && _timerMinutes > 0 ? _deadline : null;

  bool get _policyBlocked => _inSpeechRoute || _ttsBusy;

  /// 点卡片非按钮区域：仅切选中态；正在播放时无缝切到新场景继续播。
  void selectScene(String scene) {
    if (_scene == scene) return;
    _scene = scene;
    if (_playing) _audio.play(_scene);
    notifyListeners();
  }

  /// 点卡片右上角圆形按钮：当前场景则播放/停止切换，其它场景则切歌并播放。
  void tapPlayButton(String scene) {
    if (_scene == scene) {
      _playing ? stop() : play();
    } else {
      _scene = scene;
      play();
    }
  }

  void play() {
    if (_playing && !_pausedByPolicy) return;
    _pausedByPolicy = false;
    _audio.play(_scene);
    _playing = true;
    _armTimer();
    notifyListeners();
  }

  void toggle() => _playing ? stop() : play();

  /// 手动停止（保留场景选中态），同时取消策略暂停记忆。
  void stop() {
    _pausedByPolicy = false;
    _cancelTimer();
    if (_playing) _audio.stop();
    _playing = false;
    notifyListeners();
  }

  /// 切定时档位：选 0 = 不定时；播放中重算自动关闭时刻。
  void setTimer(int minutes) {
    if (_timerMinutes == minutes) return;
    _timerMinutes = minutes;
    if (_playing) _armTimer();
    notifyListeners();
  }

  /// 当前是否处在「听译 / 面对面 / 文字翻译」路由（由 NavigatorObserver 驱动）。
  void setInSpeechRoute(bool value) {
    if (_inSpeechRoute == value) return;
    _inSpeechRoute = value;
    _applyPolicy();
  }

  /// TTS 是否正在合成 / 播报（由 App 监听 TtsService 驱动）。
  void setTtsBusy(bool value) {
    if (_ttsBusy == value) return;
    _ttsBusy = value;
    _applyPolicy();
  }

  void _applyPolicy() {
    if (_policyBlocked) {
      if (!_playing) return;
      _cancelTimer();
      _audio.stop();
      _playing = false;
      _pausedByPolicy = true;
      notifyListeners();
    } else if (_pausedByPolicy) {
      _pausedByPolicy = false;
      _audio.play(_scene);
      _playing = true;
      _armTimer();
      notifyListeners();
    }
  }

  void _armTimer() {
    _closeTimer?.cancel();
    _closeTimer = null;
    if (_timerMinutes <= 0) {
      _deadline = null;
      return;
    }
    final dur = Duration(minutes: _timerMinutes);
    _deadline = DateTime.now().add(dur);
    _closeTimer = Timer(dur, () {
      _closeTimer = null;
      if (_playing) stop();
    });
  }

  void _cancelTimer() {
    _closeTimer?.cancel();
    _closeTimer = null;
    _deadline = null;
  }

  @override
  void dispose() {
    _cancelTimer();
    _audio.dispose();
    super.dispose();
  }
}

/// 把 App 级 [NoiseController] 提供给整棵树（挂在 MaterialApp.builder 之上）。
class NoiseScope extends InheritedNotifier<NoiseController> {
  const NoiseScope({super.key, required NoiseController controller, required super.child})
      : super(notifier: controller);

  static NoiseController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NoiseScope>()?.notifier;
}
