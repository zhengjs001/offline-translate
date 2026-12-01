import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// 下载任务状态（与 UI 的 PkgStatus 语义对齐，但这里是引擎内部状态）。
enum DlState { idle, downloading, paused, verifying, done, failed }

/// 下载任务：持久化到本地 JSON，支持启动恢复。
class DlTask {
  final String id;
  final Uri url;
  /// 期望的整包 SHA256（hex 小写）；为空则跳过校验。
  final String? sha256;
  /// 期望总字节数（来自 manifest `files[].size` 求和）；0 表示未知。
  /// 非 final：服务端 Content-Range 的 total 可能修正它。
  int totalBytes;
  DlState state;
  /// 已落盘字节数（含已写入 .part 的部分）。
  int receivedBytes;
  /// 若失败，记录错误码：range / sha / io / http_<code>。
  String? error;

  DlTask({
    required this.id,
    required this.url,
    required this.sha256,
    required this.totalBytes,
    this.state = DlState.idle,
    this.receivedBytes = 0,
    this.error,
  });

  double get progress {
    if (totalBytes <= 0) return state == DlState.done ? 1 : 0;
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url.toString(),
        'sha256': sha256,
        'totalBytes': totalBytes,
        'state': state.name,
        'receivedBytes': receivedBytes,
        'error': error,
      };

  /// 不可变快照：流是异步投递的，必须按发射时刻的状态拷贝，
  /// 否则订阅方会读到被后续修改过的同一对象（status 与磁盘不一致）。
  DlTask copy() => DlTask(
        id: id,
        url: url,
        sha256: sha256,
        totalBytes: totalBytes,
        state: state,
        receivedBytes: receivedBytes,
        error: error,
      );

  static DlTask fromJson(Map<String, dynamic> j) => DlTask(
        id: j['id'] as String,
        url: Uri.parse(j['url'] as String),
        sha256: j['sha256'] as String?,
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
        state: DlState.values.firstWhere(
          (s) => s.name == j['state'],
          orElse: () => DlState.idle,
        ),
        receivedBytes: (j['receivedBytes'] as num?)?.toInt() ?? 0,
        error: j['error'] as String?,
      );
}

/// 资源包下载引擎（W8）。
///
/// 能力：
/// - HTTP Range 断点续传（`.part` 已有字节直接续）
/// - 流式 SHA256（边下边算，不整包进内存）
/// - 临时 `.part` 写满并校验通过后 `rename` 原子落盘
/// - 任务状态持久化（`_tasks.json`），启动时恢复：活跃态降级为 paused
///
/// 设计为可注入 [Directory] 与 [HttpClient]，便于用本地 HTTP 服务做端到端测试。
class ModelDownloader {
  ModelDownloader({
    required this.rootDir,
    HttpClient? client,
  }) : _client = client ?? HttpClient();

  /// 模型落盘根目录（App 私有目录）。
  final Directory rootDir;
  final HttpClient _client;

  final Map<String, DlTask> _tasks = {};
  final Map<String, _Runner> _runners = {};
  final StreamController<DlTask> _changes = StreamController<DlTask>.broadcast();

  /// 状态变更流；UI 订阅后据 progress/state 刷新。
  Stream<DlTask> get changes => _changes.stream;

  DlTask? task(String id) => _tasks[id];
  List<DlTask> get tasks => List.unmodifiable(_tasks.values);

  File get _tasksFile => File('${rootDir.path}/_tasks.json');

  /// 最终文件路径（校验通过后才存在）。
  File fileFor(String id) => File('${rootDir.path}/$id.bin');

  /// 临时分片路径。
  File partFor(String id) => File('${rootDir.path}/$id.part');

  /// 加载持久化任务；进行中 / 校验中的任务恢复为 paused，等待用户续传。
  Future<void> restore() async {
    if (!await rootDir.exists()) {
      await rootDir.create(recursive: true);
    }
    if (!await _tasksFile.exists()) return;
    try {
      final raw = await _tasksFile.readAsString();
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      for (final j in list) {
        final t = DlTask.fromJson(j);
        // 崩溃 / 杀进程留下的活跃态，恢复为可续传的 paused。
        if (t.state == DlState.downloading || t.state == DlState.verifying) {
          t.state = DlState.paused;
        }
        // 最终文件在则视为完成（防御：状态文件与磁盘不一致）。
        if (await fileFor(t.id).exists()) {
          t.state = DlState.done;
          t.receivedBytes = t.totalBytes;
        }
        _tasks[t.id] = t;
      }
    } catch (_) {
      // 损坏的持久化文件：丢弃，从空开始；不阻塞启动。
    }
  }

  Future<void> _persist() async {
    if (!await rootDir.exists()) {
      await rootDir.create(recursive: true);
    }
    final list = _tasks.values.map((t) => t.toJson()).toList();
    await _tasksFile.writeAsString(jsonEncode(list), flush: true);
  }

  /// 注册 / 更新任务定义（不改状态）；供 index 解析后写入。
  void upsert(DlTask def) {
    final existing = _tasks[def.id];
    if (existing == null) {
      _tasks[def.id] = def;
    } else {
      // 保留运行态，仅更新 URL / 校验信息。
      existing.state;
      _tasks[def.id] = DlTask(
        id: def.id,
        url: def.url,
        sha256: def.sha256,
        totalBytes: def.totalBytes,
        state: existing.state == DlState.done ? DlState.done : existing.state,
        receivedBytes: existing.receivedBytes,
        error: existing.error,
      );
    }
  }

  void _emit(DlTask t) {
    if (!_changes.isClosed) _changes.add(t.copy());
  }

  /// 开始或续传下载。
  Future<void> start(String id) async {
    final t = _tasks[id];
    if (t == null) return;
    if (t.state == DlState.done || _runners.containsKey(id)) return;
    t.state = DlState.downloading;
    t.error = null;
    _emit(t);
    await _persist();

    final runner = _Runner();
    _runners[id] = runner;
    // 不 await：让调用方立即返回，进度经 changes 流推送。
    unawaited(_run(t, runner));
  }

  Future<void> _run(DlTask t, _Runner runner) async {
    final part = partFor(t.id);
    final finalFile = fileFor(t.id);
    try {
      var existing = await part.exists() ? await part.length() : 0;
      if (t.totalBytes > 0 && existing > t.totalBytes) {
        // 本地分片比预期大，说明脏数据，重下。
        await part.delete();
        existing = 0;
      }
      if (t.totalBytes > 0 && existing == t.totalBytes) {
        // 分片已完整，直接进校验。
        await _verifyAndCommit(t, part, finalFile);
        return;
      }

      final req = await _client.getUrl(t.url);
      if (existing > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final resp = await req.close();
      if (runner.cancelled) {
        await resp.drain<void>();
        return;
      }

      var appendFrom = existing;
      var restart = false;
      if (existing > 0 && resp.statusCode != HttpStatus.partialContent) {
        // 服务端不支持 Range（返回 200 全量）：只能从头写，且必须截断旧分片。
        appendFrom = 0;
        restart = true;
      }
      if (resp.statusCode != HttpStatus.ok &&
          resp.statusCode != HttpStatus.partialContent) {
        t.state = DlState.failed;
        t.error = 'http_${resp.statusCode}';
        await resp.drain<void>();
        _emit(t);
        await _persist();
        return;
      }

      // 总字节：优先 Content-Range 的 total，其次 Content-Length + 偏移，最后任务定义。
      int total = t.totalBytes;
      final cr = resp.headers.value(HttpHeaders.contentRangeHeader);
      if (cr != null) {
        final m = RegExp(r'/(\d+)$').firstMatch(cr);
        if (m != null) total = int.parse(m.group(1)!);
      } else if (resp.contentLength > 0) {
        total = appendFrom + resp.contentLength;
      }
      if (total > 0) t.totalBytes = total;

      // 续传：把已有分片先喂进 SHA256，才能保证整包摘要正确。
      // restart 时截断（FileMode.write），否则追加（FileMode.append）。
      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      final partSink = part.openWrite(mode: restart ? FileMode.write : FileMode.append);
      var sinkClosed = false;
      try {
        if (appendFrom > 0) {
          await for (final chunk in part.openRead()) {
            hashInput.add(chunk);
          }
        }

        var received = appendFrom;
        await for (final chunk in resp) {
          if (runner.cancelled) break;
          if (runner.paused) {
            // 暂停：先把已收字节落盘，保留分片供续传。
            await partSink.flush();
            await partSink.close();
            sinkClosed = true;
            t.state = DlState.paused;
            t.receivedBytes = received;
            _emit(t);
            await _persist();
            return;
          }
          partSink.add(chunk);
          hashInput.add(chunk);
          received += chunk.length;
          t.receivedBytes = received;
          _emit(t);
        }
        hashInput.close();
        await partSink.flush();
        await partSink.close();
        sinkClosed = true;

        if (runner.cancelled) return;

        // 校验 + 原子落盘（此时分片句柄已全部释放，Windows 可安全删除）。
        t.state = DlState.verifying;
        _emit(t);
        final got = digestSink.value?.toString();
        final expect = t.sha256?.toLowerCase();
        if (expect != null && expect.isNotEmpty && got != expect) {
          t.state = DlState.failed;
          t.error = 'sha';
          t.receivedBytes = 0;
          await _tryDelete(part);
          _emit(t);
          await _persist();
          return;
        }

        if (await finalFile.exists()) await finalFile.delete();
        await part.rename(finalFile.path); // 同目录 rename 原子
        t.state = DlState.done;
        t.receivedBytes = t.totalBytes > 0 ? t.totalBytes : t.receivedBytes;
        _emit(t);
        await _persist();
      } finally {
        // 异常路径确保句柄释放（暂停 / 取消分支已关闭则不重复关）。
        if (!sinkClosed) {
          try {
            await partSink.flush();
          } catch (_) {}
          try {
            await partSink.close();
          } catch (_) {}
        }
      }
    } catch (e) {
      t.state = DlState.failed;
      t.error = 'io';
      _emit(t);
      await _persist();
    } finally {
      _runners.remove(t.id);
    }
  }

  Future<void> _verifyAndCommit(DlTask t, File part, File finalFile) async {
    t.state = DlState.verifying;
    _emit(t);
    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    await for (final chunk in part.openRead()) {
      hashInput.add(chunk);
    }
    hashInput.close();
    final got = digestSink.value?.toString();
    final expect = t.sha256?.toLowerCase();
    if (expect != null && expect.isNotEmpty && got != expect) {
      t.state = DlState.failed;
      t.error = 'sha';
      t.receivedBytes = 0;
      if (await part.exists()) await part.delete();
      _emit(t);
      await _persist();
      return;
    }
    if (await finalFile.exists()) await finalFile.delete();
    await part.rename(finalFile.path);
    t.state = DlState.done;
    _emit(t);
    await _persist();
  }

  void pause(String id) {
    final t = _tasks[id];
    if (t == null || t.state != DlState.downloading) return;
    _runners[id]?.paused = true;
    t.state = DlState.paused;
    _emit(t);
    unawaited(_persist());
  }

  void cancel(String id) {
    final t = _tasks[id];
    if (t == null) return;
    _runners[id]?.cancelled = true;
    t.state = DlState.idle;
    t.receivedBytes = 0;
    t.error = null;
    _emit(t);
    unawaited(_cleanupFiles(id));
    unawaited(_persist());
  }

  /// 删除已下载包与临时文件（保留任务定义）。
  Future<void> remove(String id) async {
    final t = _tasks[id];
    if (t == null) return;
    _runners[id]?.cancelled = true;
    await _cleanupFiles(id);
    t.state = DlState.idle;
    t.receivedBytes = 0;
    t.error = null;
    _emit(t);
    await _persist();
  }

  Future<void> _cleanupFiles(String id) async {
    for (final f in [partFor(id), fileFor(id)]) {
      await _tryDelete(f);
    }
  }

  /// 删除文件，带少量重试（Windows 句柄释放有延迟，删除可能短暂失败）。
  Future<void> _tryDelete(File f) async {
    for (var i = 0; i < 5; i++) {
      try {
        if (await f.exists()) await f.delete();
        return;
      } catch (_) {
        if (i == 4) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  /// 关闭引擎（取消所有进行中的运行、释放客户端）。
  Future<void> dispose() async {
    for (final r in _runners.values) {
      r.cancelled = true;
    }
    _runners.clear();
    await _changes.close();
    _client.close(force: true);
  }
}

class _Runner {
  bool cancelled = false;
  bool paused = false;
}

/// 收集 chunked SHA256 的 Digest。
class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
