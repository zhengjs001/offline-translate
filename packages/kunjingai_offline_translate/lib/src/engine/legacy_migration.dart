import 'dart:convert';
import 'dart:io';

/// 语音合成「合包」的一次性迁移：`tts.kokoro-zh` + `tts.supertonic-3` → `tts.all`。
///
/// 为什么要迁移而不是让用户重下：两个老包合计 459 MB，新包内容一字未改，
/// 只是并到了一个目录里。重下等于纯浪费流量，旧目录还会一直占着没人认领。
///
/// 布局上能这么并，是因为两个引擎本来就分层：中文三个文件在**包根**
/// （`model.onnx` / `zh_g2p.json` / `voice.npy`），多语种整批在 `onnx/` 子目录、
/// 音色在 `voice_styles/`。文件名零重叠，并进同一个目录互不干扰。
///
/// 迁移完之后老用户点一次「下载」只是走一遍校验就变 `done` —— 文件本来就在。
class LegacyMigration {
  LegacyMigration._();

  static const String newId = 'tts.all';

  static const List<String> legacyIds = ['tts.kokoro-zh', 'tts.supertonic-3'];

  /// 迁移完成标记。放在 models/ 根下，不随任何单个包删除。
  static const String doneMarker = '_migrated_tts_all';

  static const String _markerName = '_unpacked.json';

  /// 新 manifest 里以 `.xz` 下发、而老包目录里是**原始文件**的那几份。
  ///
  /// 这是整个迁移最容易漏的一步：`.xz` 与 `.onnx` 文件名不同，下载器校验按
  /// manifest 的 `path` 找文件，找不到就判缺失 —— 用户会被要求重下 398 MB。
  /// 而这些文件其实就躺在盘上，只是「以解压后的形态存在」。所以要让它们
  /// 在解压清单里留下一条「`xxx.onnx.xz` 已经解成 `xxx.onnx`」的记录，
  /// 校验才会放行；`PackageUnpacker` 之后发现目录里没有 `.xz` 可解，直接跳过。
  static const List<String> _xzOnRemote = [
    'onnx/duration_predictor.onnx',
    'onnx/text_encoder.onnx',
    'onnx/vector_estimator.onnx',
    'onnx/vocoder.onnx',
  ];

  /// 幂等：跑过就写标记。中途失败不写，下次启动重试。
  static Future<void> run(Directory rootDir) async {
    if (!await rootDir.exists()) return;
    final flag = File('${rootDir.path}/$doneMarker');
    if (await flag.exists()) return;

    final target = Directory('${rootDir.path}/$newId');
    final oldMulti = Directory('${rootDir.path}/tts.supertonic-3');
    final oldZh = Directory('${rootDir.path}/tts.kokoro-zh');

    final hasMulti = await oldMulti.exists();
    final hasZh = await oldZh.exists();
    // 全新安装：什么都不建、也不写标记，让下载走正常流程。
    if (!await target.exists() && !hasMulti && !hasZh) return;

    // 1. 多语种目录整体改名。它的内容和新包**逐一对应**（含 voice_styles/），
    //    直接 rename 最省事；跨卷时退化成逐文件搬。
    if (!await target.exists() && hasMulti) {
      try {
        await oldMulti.rename(target.path);
      } catch (_) {
        await _moveTree(oldMulti, target);
        await _tryDeleteTree(oldMulti);
      }
    }
    await target.create(recursive: true);

    // 2. 中文三件套搬进同一个目录。marker 必须**先**合并再搬：
    //    它记的是相对包根路径，搬过去之后键和值都仍然成立。
    if (await oldZh.exists()) {
      await _mergeMarker(oldZh, target);
      await _moveTree(oldZh, target);
      await _tryDeleteTree(oldZh);
    }

    // 3. 把「老包里未压缩、新包里是 .xz」的那几份登记成已解压。
    await _registerLegacyOnnx(target);

    // 4. 清掉老 id 的任务记录，否则冷启动会把它们 restore 成两个僵尸任务。
    await _dropLegacyTasks(rootDir);

    await flag.writeAsString(DateTime.now().toUtc().toIso8601String());
  }

  /// 递归搬文件。目标已存在同名文件时**保留目标**、删掉源那份 ——
  /// 不会出现「新解压好的被老的半截文件覆盖」。
  static Future<void> _moveTree(Directory src, Directory dst) async {
    await dst.create(recursive: true);
    await for (final e in src.list(followLinks: false, recursive: true)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (name == _markerName || name == '$_markerName.tmp') continue;
      final rel = _relPath(src.path, e.path);
      final out = File('${dst.path}/$rel');
      if (await out.exists()) {
        await _tryDelete(e);
        continue;
      }
      await out.parent.create(recursive: true);
      try {
        await e.rename(out.path);
      } catch (_) {
        await e.copy(out.path);
        await _tryDelete(e);
      }
    }
  }

  static Future<void> _mergeMarker(Directory src, Directory dst) async {
    final from = await _readMarker(src);
    if (from.isEmpty) return;
    final to = await _readMarker(dst);
    var changed = false;
    for (final entry in from.entries) {
      // 目标已有同名键就不动：那说明它已经被新流程解过一遍了。
      if (to.containsKey(entry.key)) continue;
      to[entry.key] = entry.value;
      changed = true;
    }
    if (changed) await _writeMarker(dst, to);
  }

  static Future<void> _registerLegacyOnnx(Directory target) async {
    final marker = await _readMarker(target);
    var changed = false;
    for (final rel in _xzOnRemote) {
      final plain = File('${target.path}/$rel');
      if (!await plain.exists()) continue; // 没下过 / 没下完：留给正常下载补
      final key = '$rel.xz';
      if (marker.containsKey(key)) continue;
      // size 取盘上真实字节数：解压清单里的 size 就是「解压后大小」，
      // 校验时拿它和产物比对。填 0 会退化成不比大小，白丢一层校验。
      marker[key] = {'path': rel, 'size': await plain.length(), 'sha256': ''};
      changed = true;
    }
    if (changed) await _writeMarker(target, marker);
  }

  /// 删掉老 id 的任务记录。`_tasks.json` 是 `List<Map>`，格式坏了就整份丢弃 ——
  /// 里面只有运行态，丢了最坏是让用户重新点一次下载。
  static Future<void> _dropLegacyTasks(Directory rootDir) async {
    final f = File('${rootDir.path}/_tasks.json');
    if (!await f.exists()) return;
    try {
      final raw = jsonDecode(await f.readAsString());
      if (raw is! List) return;
      final kept = [
        for (final e in raw)
          if (e is Map && !legacyIds.contains(e['id'])) e,
      ];
      if (kept.length == raw.length) return;
      await f.writeAsString(jsonEncode(kept), flush: true);
    } catch (_) {
      // 解析失败：不管它，下载器自己会按「源不同就丢弃」跳过。
    }
  }

  static Future<Map<String, Map<String, dynamic>>> _readMarker(Directory dir) async {
    final f = File('${dir.path}/$_markerName');
    if (!await f.exists()) return {};
    try {
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return {};
      return {
        for (final e in raw.entries)
          if (e.value is Map) e.key.toString(): (e.value as Map).cast<String, dynamic>(),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> _writeMarker(
    Directory dir,
    Map<String, Map<String, dynamic>> marker,
  ) async {
    final f = File('${dir.path}/$_markerName');
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(marker), flush: true);
    if (await f.exists()) await f.delete();
    await tmp.rename(f.path);
  }

  static String _relPath(String root, String filePath) {
    var rel = filePath.startsWith(root) ? filePath.substring(root.length) : filePath;
    while (rel.startsWith('/') || rel.startsWith('\\')) {
      rel = rel.substring(1);
    }
    return rel.replaceAll('\\', '/');
  }

  static Future<void> _tryDelete(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {
      // Windows 上被杀毒 / 索引服务占用时会失败，留到下次启动再清。
    }
  }

  static Future<void> _tryDeleteTree(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  // ---------------------------------------------------------------- ASR 瘦身

  /// ASR 包里那份**永远不会被加载**的固定长度编码器。
  ///
  /// 早期 index 把 `fixed` 写成了必需文件，于是新包（只带动态长度版）也得把它
  /// 一起下下来 —— 191 MB，白占空间，还多一个下载失败点。后来 `requiredFiles`
  /// 已经改成 encoder 二选一，但**磁盘上那份还在**。
  static const String _asrFixed = 'asr_encoder_fixed_int8.onnx';

  /// 动态长度版。它才是引擎实际加载的那份（`_dynEncoder` 缺省为 true）。
  static const String _asrDyn = 'asr_encoder_dyn_int8.onnx';

  static const String _asrPkgId = 'asr.qwen3-asr-0.6b';

  /// 回收已装用户机器上那份多余的 encoder，返回释放的字节数（0 = 没什么可做）。
  ///
  /// **只在动态版确实存在时才删**：老包用户可能只有 fixed，删了他就没引擎用了。
  static Future<int> reclaimAsrEncoder(Directory rootDir) async {
    final dir = Directory('${rootDir.path}/$_asrPkgId');
    if (!await dir.exists()) return 0;
    final dyn = File('${dir.path}/$_asrDyn');
    final fixed = File('${dir.path}/$_asrFixed');
    if (!await dyn.exists()) return 0;
    if (!await fixed.exists()) return 0;
    final size = await fixed.length();
    try {
      await fixed.delete();
    } catch (_) {
      return 0;
    }
    return size;
  }
}
