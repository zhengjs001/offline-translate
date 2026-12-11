import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/kunjingai_platform.dart';

/// 页面常亮（问题 F）：七个页面进入即常亮，离开即恢复系统息屏。
///
/// **为什么不用 `wakelock_plus`**：那是一个带原生代码的插件，iOS 侧要走
/// CocoaPods / SPM 集成，而当前 CocoaPods 源不稳（见工程记忆里的 pod 失败记录），
/// 为一个布尔开关把出包风险抬上去不值。这里**复用已有的 `kunjingai/system`
/// 通道**，两端各加一个方法：
///   * 安卓 `WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON`：跟随窗口，**不需要
///     任何权限**，页面销毁 / 退到后台由系统自然失效；
///   * iOS `UIApplication.shared.isIdleTimerDisabled`：同样不需要权限。
///
/// **必须引用计数，不能直接 toggle**：页面栈切换时 `initState` 与 `dispose`
/// 的先后**没有保证**（新页 initState 可能早于旧页 dispose）。直接关就会互相
/// 覆盖——从听译页点进历史记录，两个回调一前一后，最终亮不亮取决于谁后跑，
/// 用户看到的是「有时候亮有时候不亮」，而且没法复现。
///
/// 失败一律静默：拿不到通道（web / 桌面 / 宿主没注册）最多是不常亮，
/// 绝不能因此让页面进不去。
class ScreenAwake {
  static const _channel = MethodChannel('kunjingai/system');

  /// 当前有多少个页面要求常亮。
  static int _holders = 0;

  /// 上一次真正下发给原生的值（避免重复 IPC 与重复日志）。
  static bool _applied = false;

  /// 是否被测试注入了假通道（widget 测试里通道无实现，调用会一直挂着）。
  static bool _testMode = false;

  /// 测试用：置 true 后不再碰真实通道。
  static set testMode(bool v) => _testMode = v;

  /// 当前计数（测试断言用）。
  static int get holders => _holders;

  /// 当前屏幕是否应当常亮。
  static bool get active => _holders > 0;

  /// 页面进入：占一个常亮名额。
  static Future<void> hold() async {
    _holders++;
    await _apply();
  }

  /// 页面离开：还一个名额。计数不会掉到 0 以下。
  static Future<void> release() async {
    if (_holders > 0) _holders--;
    await _apply();
  }

  /// 无条件清空（`AppState.dispose`、退出 SDK 时调）。
  ///
  /// 不清的话：宿主「退出离线翻译」直接拆掉整棵树时，某些页面的 dispose 可能
  /// 根本没跑（宿主自己 `Navigator.pop` 掉整段），计数就永远 > 0，
  /// 用户的屏幕再也不会自动息屏 —— 这种「进了 SDK 就一直亮」的耗电问题很难查。
  static Future<void> reset() async {
    _holders = 0;
    await _apply();
  }

  static Future<void> _apply() async {
    final want = _holders > 0;
    if (want == _applied) return;
    _applied = want;
    if (_testMode) return;
    // 桌面 / web 没有这个通道，调用会抛 MissingPluginException。
    if (!KunjingAiPlatform.isSupported) return;
    try {
      await _channel.invokeMethod<bool>('keepScreenOn', {'on': want});
    } catch (_) {
      // 通道异常：保持静默，最多不常亮。
    }
  }
}

/// 给**无状态页面**用的常亮壳（历史记录页是 StatelessWidget）。
///
/// 有状态页面直接在 `initState` / `dispose` 里调 [ScreenAwake.hold] /
/// [ScreenAwake.release] 就行；这个壳只是把同样两行包成一个 widget，
/// 省得为一个页面把它改造成 StatefulWidget（那会牵动已有的 golden 与用例）。
///
/// 不改变布局：`child` 原样返回，外层不套任何 Padding / Box。
class ScreenAwakeKeeper extends StatefulWidget {
  const ScreenAwakeKeeper({super.key, required this.child});

  final Widget child;

  @override
  State<ScreenAwakeKeeper> createState() => _ScreenAwakeKeeperState();
}

class _ScreenAwakeKeeperState extends State<ScreenAwakeKeeper> {
  @override
  void initState() {
    super.initState();
    // 不 await：常亮是「顺手的事」，不能因为它把首帧拖慢一拍。
    unawaited(ScreenAwake.hold());
  }

  @override
  void dispose() {
    unawaited(ScreenAwake.release());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
