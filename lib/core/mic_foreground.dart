import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 同声传译保活：把进程提到 foreground service（type=microphone）优先级。
///
/// 解决两件事，缺一件锁屏就录不成：
///
/// 1. **后台麦克风封禁**：Android 9 起后台应用不能采麦克风，锁屏后
///    `AudioRecord` 要么抛异常，要么「启动成功但回调全是静音」—— 界面还在
///    「录音中」，ASR 一个字都识别不出来。带 microphone 类型的前台服务是唯一豁免。
/// 2. **Cached Apps Freezer**：Android 12 起 cached 进程被冻结，CPU 停摆，
///    实时流的回调和 ONNX 推理一起卡死。
///
/// 这里只做「桥」，通知与唤醒锁由原生 [MicCaptureService] 持有。
/// 非 Android 平台（桌面 / 单测）静默空转，绝不因为通道缺失影响录音。
class MicForeground {
  static const _channel = MethodChannel('kunjingai/mic');

  static bool _running = false;

  static String _lastText = '';

  /// 仅测试用：让 [supported] 在桌面宿主上也为真，以便验证通道契约。
  @visibleForTesting
  static bool debugForceSupported = false;

  /// 仅测试用：归零内部状态，避免用例之间互相污染。
  @visibleForTesting
  static void debugReset() {
    _running = false;
    _lastText = '';
    debugForceSupported = false;
  }

  @visibleForTesting
  static bool get debugRunning => _running;

  /// 只有 Android 有这套前台服务；iOS 走 `UIBackgroundModes=audio`。
  static bool get supported => debugForceSupported || Platform.isAndroid;

  /// 开始（或确认）保活。返回 false 表示前台服务没起来 —— 大概率是
  /// Android 12+ 的后台启动限制，此时录音在前台照常，但切后台会被掐。
  static Future<bool> start({String text = '正在同声传译'}) async {
    if (!supported) return false;
    _lastText = text;
    try {
      final ok = await _channel.invokeMethod<bool>('start', {'text': text});
      _running = ok ?? false;
      return _running;
    } catch (_) {
      _running = false;
      return false;
    }
  }

  /// 改通知文案（暂停 / 继续）。服务没起来就补一次 start，不能只发 update：
  /// 原生侧会直接丢掉对不存在服务的 update。
  static Future<void> update(String text) async {
    if (!supported) return;
    if (!_running) {
      await start(text: text);
      return;
    }
    if (text == _lastText) return;
    _lastText = text;
    try {
      await _channel.invokeMethod<void>('update', {'text': text});
    } catch (_) {
      // 通道异常不该影响翻译本身，下一次状态切换会再试。
    }
  }

  /// 会话结束（保存 / 离开页面 / 出错）时收掉通知与服务。
  static Future<void> stop() async {
    if (!supported || !_running) return;
    _running = false;
    _lastText = '';
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}
