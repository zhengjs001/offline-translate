import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 系统层麦克风是否真的允许录音。
///
/// **为什么不能只看 `record.hasPermission()`**：安卓上运行时权限可以显示
/// 已授予（`granted=true`），但 AppOps 的 `RECORD_AUDIO` 仍是 `ignore`
/// （权限管理里被禁、或被系统隐私策略拦下）。这时 record 插件把请求交给
/// AudioRecord，AudioPolicy 直接回 `recording not allowed for uid ...`，
/// AudioRecord 初始化失败，抛
/// `PlatformException(record, PCM reader failed to initialize.)`。
/// 如果只按「开麦异常」提示成「录音或识别失败，请重试」，用户根本想不到
/// 是权限问题。
///
/// 这里经 `kunjingai/system.micAllowed` 问原生：安卓查运行时权限 + AppOps，
/// iOS 查 AVCaptureDevice 授权状态。**必须在 `record.hasPermission()` 之后
/// 调用** —— iOS 的系统授权弹框由 record 的 hasPermission 负责弹。
///
/// 取不到（老宿主未实现该通道方法 / 桌面 / Web）一律返回 true：不拦，
/// 交给开麦时自然判断，绝不因为探测失败把正常用户挡在门外。
class MicPermission {
  MicPermission._();

  static const _channel = MethodChannel('kunjingai/system');

  static bool get _mobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// 系统层是否允许录音。非移动端 / 通道不可用时返回 true。
  static Future<bool> osAllowed() async {
    if (!_mobile) return true;
    try {
      return await _channel.invokeMethod<bool>('micAllowed') ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 开麦异常时该弹的文案键：系统层录音权限被禁 → 「没有麦克风权限」，
  /// 其余才是通用的「录音或识别失败，请重试」。
  static Future<String> failureKey() async =>
      await osAllowed() ? 'listen.recFailed' : 'listen.micDenied';
}
