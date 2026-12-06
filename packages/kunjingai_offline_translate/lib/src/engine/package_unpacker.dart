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

  /// 每个目录同一时刻只允许一个解压任务。
  ///
  /// 两条路径会同时触发解压：下载器在任务置 done 后 fire-and-forget 解一遍，
  /// 用户此时点播报又会走 `resolveModelDir → ensure`。两个 isolate 同时写
  /// `model.onnx.part` 会互相覆盖，或者 rename 时源文件已被对方删掉 → 解压失败、
  /// 包永远缺文件。这里让后到的一个直接复用前一个的 Future。
  static final Map<String, Future<int>> _inflight = {};

  /// 解码执行器。生产走 [compute]（后台 isolate），`flutter test` 可替换成同步调用。
  ///
  /// 为什么要这个钩子：`compute` 依赖 isolate 回包，而 `flutter_test` 的 zone
  /// 收不到那条消息 —— 单测里 await 会一直挂着，30 秒后超时，看起来像「解压坏了」，
  /// 实际是测试环境跑不了 isolate。替换掉执行器后，测试覆盖的仍是同一套
  /// 解码 + 落盘逻辑（[decodeXzToFile] 本身是纯同步函数），只是不跨 isolate。
  @visibleForTesting
  static Future<int> Function(Map<String, String> args)? debugDecodeRunner;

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
  ///
  /// 并发安全：同一目录正在解压时，第二次调用直接等第一次的结果，不重复解。
  static Future<int> ensure(Directory dir, {List<String> only = const []}) async {
    final key = dir.path;
    final running = _inflight[key];
    if (running != null) return running;
    // 存 `_ensureInner` 的 Future 本身（不带清理逻辑）：并发调用方 await 它时
    // 拿到的是同一个结果，而清理由**第一个**调用方在自己的 finally 里做。
    final fut = _ensureInner(dir, only: only);
    _inflight[key] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(key);
    }
  }

  /// `root` 下的相对路径，分隔符统一成 `/`。
  ///
  /// 清单键必须是**相对包根的路经**而不是裸文件名：合包之后 `onnx/tts.json.xz`
  /// 与包根任何同名文件会撞在同一个键上（先解的覆盖后解的，校验时一路报缺失）。
  static String _relPath(String root, String filePath) {
    var rel = filePath.startsWith(root) ? filePath.substring(root.length) : filePath;
    while (rel.startsWith('/') || rel.startsWith('\\')) {
      rel = rel.substring(1);
    }
    return rel.replaceAll('\\', '/');
  }

  static Future<int> _ensureInner(
    Directory dir, {
    List<String> only = const [],
  }) async {
    if (!await dir.exists()) return 0;
    final root = dir.path;
    final pending = <({String rel, File file})>[];
    // `recursive: true`：合包后多语种那批 onnx 落在 `onnx/` 子目录里，
    // 只扫一层会把它们当「没有压缩包」直接放过，下载完成却永远解不出来。
    await for (final e in dir.list(followLinks: false, recursive: true)) {
      if (e is! File) continue;
      final rel = _relPath(root, e.path);
      if (!rel.endsWith(xzSuffix)) continue;
      // `only` 老调用点传的是裸文件名，这里两种写法都认，避免调用方跟着改。
      if (only.isNotEmpty &&
          !only.contains(rel) &&
          !only.contains(rel.split('/').last)) {
        continue;
      }
      pending.add((rel: rel, file: e));
    }
    if (pending.isEmpty) return 0;

    active.value = dir.path;
    try {
      final marker = Map<String, UnpackedEntry>.of(await readMarker(dir));
      var done = 0;
      for (final item in pending) {
        final rel = item.rel;
        final src = item.file;
        final outRel = rel.substring(0, rel.length - xzSuffix.length);
        final out = File('$root/$outRel');
        // 子目录要先建出来，否则解码器写 .part 时 ENOENT。
        await out.parent.create(recursive: true);

        // 已经解过（清单有记录且产物在、大小对得上）：只补删压缩包。
        final known = marker[rel];
        if (known != null &&
            known.path == outRel &&
            await out.exists() &&
            (known.size <= 0 || await out.length() == known.size)) {
          await _tryDelete(src);
          continue;
        }

        final args = <String, String>{'src': src.path, 'dst': out.path};
        final runner = debugDecodeRunner;
        final size = runner != null
            ? await runner(args)
            : await compute(decodeXzToFile, args);
        if (size <= 0) {
          throw const FileSystemException('xz 解压失败');
        }
        marker[rel] = UnpackedEntry(
          path: outRel,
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
///
/// 公开是为了让单测把它包一层同步执行器塞给 [PackageUnpacker.debugDecodeRunner]
/// —— 测试环境跑不了 `compute`，但解码逻辑本身还是要被测到的。
@visibleForTesting
int decodeXzToFile(Map<String, String> args) {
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
