import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';

/// 资源包里 `*.xz` 文件的解压器。
///
/// 为什么要有这一层：语音模型是 int8 权重，直传 onnx 时下载量比压缩后多
/// 13~14%（Kokoro 91.16 MB → 78.22 MB）。压缩包能省的是**下载流量**，
/// 但解压后如果还留着 `.xz`，磁盘上就变成 169 MB —— 反而更差。
/// 所以这里的策略是：**解压成功即删除压缩包**，并写一份清单（[_markerName]）
/// 记录「哪个压缩包已经解成哪个文件、多大」。
///
/// 这份清单是下载校验的必要条件：manifest 里登记的是 `model.onnx.xz`，
/// 解压后它已经不存在了。`ModelDownloader.verify` / `restore` 必须认清单，
/// 否则「检查更新」会一路报缺失、冷启动会把包判成未完成并倒回 idle，
/// 用户点下载就会白下 78 MB。
class PackageUnpacker {
  PackageUnpacker._();

  /// 解压清单文件名。放在包目录内，随包一起删除，不需要单独的生命周期管理。
  static const String markerName = '_unpacked.json';

  static const String xzSuffix = '.xz';

  /// 正在解压的包目录路径（UI 可以据此显示「准备中」，避免点进页面像卡死）。
  static final ValueNotifier<String?> active = ValueNotifier<String?>(null);

  /// 读取解压清单：`压缩包文件名 -> 解压结果`。
  ///
  /// 清单损坏 / 不存在都返回空表，调用方按「没解压过」处理即可 —— 这条路径
  /// 只在下载校验与解压入口用到，不能因为它抛异常把整个下载状态带崩。
  static Future<Map<String, UnpackedEntry>> readMarker(Directory dir) async {
    final f = File('${dir.path}/$markerName');
    if (!await f.exists()) return const {};
    try {
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return const {};
      return {
        for (final e in raw.entries)
          if (e.value is Map)
            e.key.toString(): UnpackedEntry.fromJson(
              (e.value as Map).cast<String, dynamic>(),
            ),
      };
    } catch (_) {
      return const {};
    }
  }

  /// 确保包目录内的压缩包都已解压。
  ///
  /// 幂等且便宜：没有 `.xz` 时只做一次目录列举（[Directory.list] 一个小目录
  /// 是微秒级），所以可以直接挂在「解析模型目录」这种高频路径上。
  ///
  /// [only] 给单文件场景用（例如只想确保 `model.onnx` 就位）；传空表示全解。
  /// 返回本次实际解压的文件数。
  static Future<int> ensure(Directory dir, {List<String> only = const []}) async {
    if (!await dir.exists()) return 0;
    final pending = <File>[];
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith(xzSuffix)) continue;
      if (only.isNotEmpty && !only.contains(name)) continue;
      pending.add(e);
    }
    if (pending.isEmpty) return 0;

    active.value = dir.path;
    try {
      final marker = Map<String, UnpackedEntry>.of(await readMarker(dir));
      var done = 0;
      for (final src in pending) {
        final name = src.uri.pathSegments.last;
        final outName = name.substring(0, name.length - xzSuffix.length);
        final out = File('${dir.path}/$outName');

        // 已经解过（清单有记录且产物在、大小对得上）：只补删压缩包。
        final known = marker[name];
        if (known != null &&
            known.path == outName &&
            await out.exists() &&
            (known.size <= 0 || await out.length() == known.size)) {
          await _tryDelete(src);
          continue;
        }

        final size = await compute(_decodeXzToFile, <String, String>{
          'src': src.path,
          'dst': out.path,
        });
        if (size <= 0) {
          throw const FileSystemException('xz 解压失败');
        }
        marker[name] = UnpackedEntry(
          path: outName,
          size: size,
          // xz 容器自带 CRC64，解码通过即内容正确，不需要在这里再算一遍
          // 91 MB 的 SHA256（手机上要多花好几秒）。
          sha256: '',
        );
        await _writeMarker(dir, marker);
        await _tryDelete(src);
        done++;
      }
      return done;
    } finally {
      active.value = null;
    }
  }

  static Future<void> _writeMarker(
    Directory dir,
    Map<String, UnpackedEntry> marker,
  ) async {
    final tmp = File('${dir.path}/$markerName.tmp');
    await tmp.writeAsString(
      jsonEncode({for (final e in marker.entries) e.key: e.value.toJson()}),
      flush: true,
    );
    await tmp.rename('${dir.path}/$markerName');
  }

  static Future<void> _tryDelete(File f) async {
    for (var i = 0; i < 3; i++) {
      try {
        if (await f.exists()) await f.delete();
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }
}

/// 清单条目：压缩包解出来的文件。
@immutable
class UnpackedEntry {
  final String path;
  final int size;
  final String sha256;

  const UnpackedEntry({
    required this.path,
    required this.size,
    this.sha256 = '',
  });

  Map<String, dynamic> toJson() => {'path': path, 'size': size, 'sha256': sha256};

  static UnpackedEntry fromJson(Map<String, dynamic> j) => UnpackedEntry(
        path: (j['path'] as String?) ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        sha256: (j['sha256'] as String?) ?? '',
      );
}

/// 在后台 isolate 里解码，避免 4~5 秒的解压把 UI 卡住（主线程还要画进度）。
///
/// 一次性把压缩包读进内存再整体解出：内存峰值约为「压缩 + 解压」之和
/// （Kokoro 是 78 + 91 MB）。换成流式只能省下解压那一半，代码复杂度却要翻倍，
/// 而这条路径只在首次安装后跑一次，值得用内存换简单。
int _decodeXzToFile(Map<String, String> args) {
  final src = File(args['src']!);
  final dstPath = args['dst']!;
  final comp = src.readAsBytesSync();
  final out = XZDecoder().decodeBytes(comp);
  if (out.isEmpty) return 0;
  final tmp = File('$dstPath.part');
  tmp.writeAsBytesSync(Uint8List.fromList(out), flush: true);
  if (File(dstPath).existsSync()) File(dstPath).deleteSync();
  tmp.renameSync(dstPath);
  return out.length;
}
