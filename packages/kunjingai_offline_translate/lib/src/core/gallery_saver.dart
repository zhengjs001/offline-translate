import 'package:flutter/services.dart';

/// 存图到系统相册的结果。
///
/// 区分「没权限」和「写失败」是因为提示语要不同：前者用户能自己去设置里开，
/// 后者只能重试。混成一句「保存失败」会让人无从下手。
enum GallerySaveStatus { ok, denied, failed }

/// 把本地图片文件写进系统相册（走 `kunjingai/system` 原生通道）。
///
/// 为什么不用第三方的 gallery saver 插件：这条路只有两步（Q+ 走 MediaStore，
/// Q 以下落到公共 Pictures 目录），自己写反而少一个依赖、也少一层「插件把异常
/// 吞了」的风险 —— 之前的假成功就是「只说保存了、其实没写」。
class GallerySaver {
  static const _channel = MethodChannel('kunjingai/system');

  /// 测试注入口：widget 测试里平台通道没有实现，不替身的话断言到的永远是
  /// 「保存失败」，测不出真实分支。
  static Future<GallerySaveStatus> Function(String path)? _override;
  static set overrideForTest(Future<GallerySaveStatus> Function(String path)? fn) =>
      _override = fn;

  /// [path] 必须是本地绝对路径。返回值见 [GallerySaveStatus]。
  static Future<GallerySaveStatus> save(String path) async {
    final override = _override;
    if (override != null) return override(path);
    try {
      final r = await _channel
          .invokeMethod<String>('saveImageToGallery', {'path': path})
          .timeout(const Duration(seconds: 10));
      return switch (r) {
        'ok' => GallerySaveStatus.ok,
        'denied' => GallerySaveStatus.denied,
        _ => GallerySaveStatus.failed,
      };
    } on PlatformException catch (e) {
      // 老版本原生实现用 error 回报，两种口径都认。
      return e.code == 'permission_denied'
          ? GallerySaveStatus.denied
          : GallerySaveStatus.failed;
    } catch (_) {
      return GallerySaveStatus.failed;
    }
  }
}
