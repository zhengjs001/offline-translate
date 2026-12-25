import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 「清除缓存」的真实实现：把 App 产生的**所有**数据删干净。
///
/// 目标是「等同于重新装了一个 APK」——
/// - 已下载的语音模型包（ASR + TTS，约 1.1 GB）
/// - 翻译历史、拍照原图
/// - 主题 / 界面语言 / 各屏语种对
/// - 协议同意状态（清完再启动会重新弹同意页）
/// - 识别中间件、TTS 音频、下载分片等临时文件
///
/// 只删「应用私有目录里的内容」，不动目录本身：某些 ROM 上把 support 目录
/// 整个删掉后 path_provider 拿到的路径会失效，重建反而更容易出错。
class AppWipe {
  const AppWipe._();

  /// 可能产生数据的目录。
  ///
  /// 四个都要：
  /// - support：`models/`（模型）、拍照落盘
  /// - documents：用户可见的导出文件
  /// - temp：录音回退用的 wav、TTS 临时 wav
  /// - cache：下载分片、ML Kit 缓存
  ///
  /// Android 上这几个路径可能互为父子或重复，按 path 去重后再删，
  /// 否则会对着已删目录再删一次。
  static Future<List<Directory>> _targets() async {
    final out = <Directory>[];
    final seen = <String>{};

    Future<void> add(Future<Directory> Function() get) async {
      try {
        final d = await get();
        if (seen.add(d.path)) out.add(d);
      } catch (_) {
        // 某个目录不可用（平台不支持 / 通道异常）：跳过，不影响其余。
      }
    }

    await add(getApplicationSupportDirectory);
    await add(getApplicationDocumentsDirectory);
    await add(getTemporaryDirectory);
    await add(getApplicationCacheDirectory);

    // Android 额外有「外部私有目录」`Android/data/<pkg>/files`。引擎加载模型时
    // 会把它当回退路径（开发期 adb push 用），正常下载不落这儿，但一旦残留，
    // 只清上面四个目录就清不掉。iOS / 桌面调用会抛异常，下面 catch 掉。
    //
    // 不能走上面的 add()：getExternalStorageDirectory 返回 Directory?，且部分
    // 平台直接 UnsupportedError，需要单独判空 + 兜异常。
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null && seen.add(ext.path)) out.add(ext);
    } catch (_) {
      // 平台不支持 / 通道异常：跳过，不影响其余目录。
    }

    return out;
  }

  /// 当前占用字节数。进入「我的」页时调一次，用于显示（全量口径，供诊断/测试用）。
  static Future<int> measureBytes() async {
    var total = 0;
    for (final d in await _targets()) {
      total += await _sizeOf(d);
    }
    return total;
  }

  /// 缓存目录：临时目录 + 缓存目录（ML Kit / TTS / 录音中间文件、下载分片）。
  ///
  /// Q3（12-25 改版）：「清理缓存」只清这两处 —— 模型（support/models）、
  /// 翻译记录与拍照原图（support）、偏好与协议同意状态都保留。
  static Future<List<Directory>> _cacheTargets() async {
    final out = <Directory>[];
    final seen = <String>{};
    Future<void> add(Future<Directory> Function() get) async {
      try {
        final d = await get();
        if (seen.add(d.path)) out.add(d);
      } catch (_) {}
    }

    await add(getTemporaryDirectory);
    await add(getApplicationCacheDirectory);
    return out;
  }

  /// 当前缓存占用字节数（「我的 → 清理缓存」显示的数值）。
  static Future<int> measureCacheBytes() async {
    var total = 0;
    for (final d in await _cacheTargets()) {
      total += await _sizeOf(d);
    }
    return total;
  }

  /// 只清缓存，返回释放的字节数；模型、历史与偏好不动。
  static Future<int> clearCacheFiles() async {
    var freed = 0;
    for (final d in await _cacheTargets()) {
      freed += await _purge(d);
    }
    return freed;
  }

  /// 删除全部数据，返回释放的字节数。
  static Future<int> wipeFiles() async {
    var freed = 0;
    for (final d in await _targets()) {
      freed += await _purge(d);
    }
    return freed;
  }

  static Future<int> _sizeOf(Directory dir) async {
    var total = 0;
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) {
          try {
            total += await e.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  /// 删掉目录里的内容，但保留目录本身。
  static Future<int> _purge(Directory dir) async {
    var freed = 0;
    List<FileSystemEntity> entries;
    try {
      if (!await dir.exists()) return 0;
      entries = dir.listSync(followLinks: false);
    } catch (_) {
      return 0;
    }
    for (final e in entries) {
      try {
        if (e is File) {
          freed += await e.length();
          await e.delete();
        } else if (e is Directory) {
          freed += await _sizeOf(e);
          await e.delete(recursive: true);
        } else if (e is Link) {
          await e.delete();
        }
      } catch (_) {
        // 单个文件删不掉就跳过：模型文件可能正被 ONNX 会话 mmap 持有，
        // 个别 ROM 会拒绝删除。留下一个旧文件不影响「重新下载」的流程，
        // 但让整个清理挂在半路不行。
      }
    }
    return freed;
  }

  /// 人类可读的容量。与「我的」页原来那位小数风格一致：`24.8 MB`。
  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    const kb = 1024;
    const mb = kb * 1024;
    const gb = mb * 1024;
    if (bytes >= gb) {
      final v = bytes / gb;
      return '${v.toStringAsFixed(v >= 10 ? 0 : 2)} GB';
    }
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    return '${(bytes / kb).toStringAsFixed(0)} KB';
  }
}
