import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 旧版 Qwen3 MT 变体目录的探测与清理（方案 14 §3.3）。
///
/// 2026-12-10 起 MT 整包只留 int4；老用户盘上可能还躺着 int8（约 1.23 GB）
/// 或 int8g（约 768 MB）的独立目录。它们不再被 index 引用，属于净占空间的
/// 死数据 —— 但要**先提示、再清理**，不能静默删用户数据。
///
/// 只认下面这四个确切目录名，不做模糊匹配：`mt1` 目录里的同族残留由
/// `ModelDownloader._pruneStaleGraphs()` 在下完新包时按清单清理，两边职责不同。
class LegacyMtPack {
  const LegacyMtPack._();

  static const List<String> dirNames = <String>[
    'qwen3-0.6b-int8',
    'qwen3-0.6b-int8g',
    'mt.qwen3-0.6b-int8',
    'mt.qwen3-0.6b-int8g',
  ];

  /// 找到的旧包目录。`extraRoot` 是当前下载器根目录（测试可注入临时目录）。
  static Future<List<Directory>> find({Directory? extraRoot}) async {
    final roots = <String>{};
    if (extraRoot != null) roots.add(extraRoot.path);
    try {
      roots.add((await getApplicationSupportDirectory()).path);
    } catch (_) {
      // 非 Flutter 运行环境（纯 Dart 单测）拿不到平台目录，只查注入的 root。
    }
    final found = <Directory>[];
    for (final root in roots) {
      for (final name in dirNames) {
        final dir = Directory('$root${Platform.pathSeparator}$name');
        if (await dir.exists()) found.add(dir);
      }
    }
    return found;
  }

  /// 删除旧包目录，返回释放的字节数（估算，用于提示文案）。
  ///
  /// 单个目录删除失败不影响其它目录，也不抛给调用方：清理是收尾优化，
  /// 失败最多多占空间，不能让刚下完的新包判成失败。
  static Future<int> clear({Directory? extraRoot}) async {
    var freed = 0;
    for (final dir in await find(extraRoot: extraRoot)) {
      try {
        freed += _sizeOf(dir);
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    return freed;
  }

  static int _sizeOf(Directory dir) {
    try {
      return dir
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .fold<int>(0, (sum, f) => sum + f.lengthSync());
    } catch (_) {
      return 0;
    }
  }
}
