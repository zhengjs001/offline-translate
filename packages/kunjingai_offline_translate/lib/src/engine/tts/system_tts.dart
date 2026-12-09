import 'package:flutter/services.dart';

/// 系统发音人（iOS `AVSpeechSynthesizer` / 安卓 `TextToSpeech`）的 Dart 侧门面。
///
/// 用途只有一个：**神经网络 TTS 放不下内存时的兜底**。跑在系统进程里，
/// 对本进程零内存成本，代价是音色与韵律差一档。
///
/// 通道 `kunjingai/systts`：
/// - `available` → bool
/// - `speak {text, lang, rate}` → int（本次播报的代号）
/// - `stop` → nil
/// - 原生 → Dart：`onDone {gen, cancelled}`，播完或被打断时回调
///
/// **安卓侧暂未实现**：这个方法在安卓上抛 `MissingPluginException`，
/// [isAvailable] 返回 false，调用方按「放不下就只显示文字」回落 —— 与加这个
/// 通道之前的行为完全一致，不会引入新问题。
class SystemTts {
  static const _ch = MethodChannel('kunjingai/systts');

  /// 一次性探测结果。通道不存在（桌面 / 安卓 / 单测）时永久置 false，
  /// 免得每句播报都白跑一次通道往返（约 1 ms，但在每句的路径上）。
  static bool _unsupported = false;
  static bool _hooked = false;
  static void Function()? _onDone;

  static Future<bool> isAvailable() async {
    if (_unsupported) return false;
    try {
      final ok = await _ch.invokeMethod<bool>('available');
      _hook();
      if (ok != true) _unsupported = true;
      return ok == true;
    } on MissingPluginException {
      _unsupported = true;
      return false;
    } catch (_) {
      _unsupported = true;
      return false;
    }
  }

  /// 原生回报「播完了」。同一时刻只有一个播报，所以回调不需要排队。
  static void onDone(void Function() cb) {
    _onDone = cb;
    _hook();
  }

  static void _hook() {
    if (_hooked) return;
    _hooked = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'onDone') _onDone?.call();
      return null;
    });
  }

  /// 开始播报。返回 false 表示没播起来（通道缺失、发音人不可用、空文本）。
  ///
  /// [rate] 是 0~1 的抽象语速（iOS 默认 0.5），不是字/分钟。
  static Future<bool> speak(String text, {required String lang, double rate = 0.5}) async {
    if (text.trim().isEmpty) return false;
    try {
      final id = await _ch.invokeMethod<int>('speak', {
        'text': text,
        'lang': lang,
        'rate': rate,
      });
      return (id ?? 0) > 0;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stop() async {
    try {
      await _ch.invokeMethod<void>('stop');
    } catch (_) {
      // 停不下来不该反过来影响调用方（它接下来还要播下一句）。
    }
  }

  /// 估算这段文本念完要多久，只用于**兜底定时器**：原生 `onDone` 正常会到，
  /// 但打断 / 通道异常时可能丢，丢了气泡就会一直转圈。
  ///
  /// 系数取自实测（系统发音人默认语速）：中文约 4.4 字/秒、英文约 15 字符/秒。
  /// 宁可估长一点 —— 估短了会在还在念的时候把状态清掉。
  static int estimateMs(String text, String lang) {
    final cjk = RegExp(r'[\u4e00-\u9fff]').allMatches(text).length;
    final isCjk = lang.toLowerCase().startsWith('zh') || cjk * 2 > text.length;
    final ms = isCjk ? (text.length / 4.4 * 1000) : (text.length / 15 * 1000);
    return ms.round().clamp(600, 30000);
  }
}
