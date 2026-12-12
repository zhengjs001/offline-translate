// 本文件的三条用例已按 20 号问题 C 作废，仅保留 skip 与原始断言（注释掉）以便追溯：
// iOS 后台会话没有 Range，停滞重投 = 每次从 0 开始，大文件永远下不完；
// 24 小时必达改由 `BgSession` 原生重投 + `resumeData`（23 号问题 D）与安卓
// DownloadManager 承接。辅助类因此暂时无人引用，统一在此忽略。
// ignore_for_file: unused_element

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/native_bg_transfer.dart';

/// 一个**永远不会推事件**的后台会话。
///
/// 12-10 现场：MT 包 528 MB 那个权重下到 36 MB（整体 7%）后，原生既不报错也
/// 不完成 —— 后台会话默认资源超时 7 天，`waitsForConnectivity` 又让它在「系统
/// 认为有网」时一直挂着。Dart 侧原本只在这里傻等，界面上就是「一直 7%」。
class _SilentBg {
  final List<List<Map<String, String>>> enqueued = [];
  final List<List<String>> cancelled = [];

  /// 当前「系统侧还在跑」的文件 id；取消就从这里移除。
  final Set<String> active = {};

  /// `bgState` 被探了几次 —— 用来验证「判死之前确实对过真值」。
  int snapshots = 0;

  /// 快照里报的字节数。默认 0（真·停滞）；测试可注入一个会增长的函数，
  /// 模拟「App 在后台、事件收不到但数据其实在流」。
  int Function(String id)? liveDone;

  MethodChannel get _ch => const MethodChannel(NativeBgTransfer.channelName);

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, (call) async {
      switch (call.method) {
        case 'bgEnqueue':
          final args = call.arguments as Map?;
          final files = (args?['files'] as List?) ?? const [];
          final batch = [
            for (final f in files) (f as Map).cast<String, String>(),
          ];
          enqueued.add(batch);
          active.addAll(batch.map((f) => f['id']!));
          return <String, dynamic>{};
        case 'bgCancel':
          final args = call.arguments as Map?;
          final ids = [
            for (final id in (args?['ids'] as List?) ?? const []) '$id',
          ];
          cancelled.add(ids);
          active.removeAll(ids);
          return null;
        case 'bgState':
          snapshots++;
          return <String, dynamic>{
            'nativeTasks': [
              for (final id in active)
                {
                  'id': id,
                  'done': liveDone?.call(id) ?? 0,
                  'total': 0,
                  'state': 'running',
                  'error': '',
                },
            ],
          };
      }
      return null;
    });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, null);
  }
}

/// manifest + 文件的本地服务，支持 Range（回落路径要能续传）。
class _Srv {
  final HttpServer server;
  final Map<String, List<int>> files;
  final Map<String, String> shas = {};

  _Srv._(this.server, this.files) {
    files.forEach((p, b) => shas[p] = sha256.convert(b).toString());
    server.listen(_handle);
  }

  static Future<_Srv> start(Map<String, List<int>> files) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _Srv._(s, files);
  }

  Uri get manifestUri =>
      Uri.parse('http://127.0.0.1:${server.port}/pkg/manifest.json');

  Future<void> stop() => server.close(force: true);

  void _handle(HttpRequest req) {
    final path = req.uri.path.startsWith('/')
        ? req.uri.path.substring(1)
        : req.uri.path;
    final res = req.response;

    if (path == 'pkg/manifest.json') {
      res.statusCode = HttpStatus.ok;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({
        'packageId': 'mt',
        'version': '1.0.0',
        'files': [
          for (final e in files.entries)
            {'path': e.key, 'size': e.value.length, 'sha256': shas[e.key]},
        ],
      }));
      res.close();
      return;
    }

    final rel = path.startsWith('pkg/') ? path.substring(4) : path;
    final bytes = files[rel];
    if (bytes == null) {
      res.statusCode = HttpStatus.notFound;
      res.close();
      return;
    }

    final range = req.headers.value(HttpHeaders.rangeHeader);
    final m = range == null ? null : RegExp(r'bytes=(\d+)-').firstMatch(range);
    if (m != null) {
      final start = int.parse(m.group(1)!);
      if (start >= bytes.length) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${bytes.length}',
        );
        res.close();
        return;
      }
      final slice = bytes.sublist(start);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${bytes.length - 1}/${bytes.length}',
      );
      res.headers.contentLength = slice.length;
      res.add(slice);
      res.close();
      return;
    }

    res.statusCode = HttpStatus.ok;
    res.headers.contentLength = bytes.length;
    res.add(bytes);
    res.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late _SilentBg bg;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('dl_stall_');
    bg = _SilentBg()..install();
  });

  tearDown(() async {
    bg.dispose();
    if (await tmp.exists()) {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('原生停滞 → 取消并回落前台续传，最终完成（不再永远停在 7%）', () async {
    // ⚠️ 旧规格，已按 20 号问题 C 作废：iOS 后台会话**没有 Range**，停滞重投
    // = 每次从 0 开始，900 MB 永远下不完。现状是「只记账、继续等」。
    // 24 小时必达改由 `BgSession` 原生重投 + `resumeData` 承接（23 号问题 D，
    // 安卓侧对应 DownloadManager）。新机制落定后由 download_recover_test 与
    // iOS 原生用例覆盖，这里跳过而不是删掉，保留可追溯的判断依据。
    markTestSkipped('iOS 后台停滞回落已作废（20 号问题 C / 23 号问题 D）');
    return;

//     final payload = List<int>.generate(200 * 1024, (i) => i % 251);
//     final srv = await _Srv.start({'model_int4.onnx.data': payload});

//     final dl = ModelDownloader(
//       rootDir: tmp,
//       bgTransfer: NativeBgTransfer(),
//       stallTimeout: const Duration(milliseconds: 200),
//       maxRetries: 0,
//     );
//     dl.upsert(DlTask(id: 'mt', url: srv.manifestUri, sha256: null, totalBytes: 0));
//     await dl.start('mt');

//     final end = await dl.changes
//         .firstWhere((t) => t.state == DlState.done || t.failedOnce)
//         .timeout(const Duration(seconds: 20));

//     expect(bg.enqueued.length, 1, reason: 'maxRetries=0 只投递一次就该放弃原生');
//     expect(
//       bg.cancelled.any((ids) => ids.contains('mt|model_int4.onnx.data')),
//       isTrue,
//       reason: '停滞必须把原生任务撤掉，否则它会在系统里挂到明天',
//     );
//     expect(end.state, DlState.done, reason: '回落前台后应把文件真正下完');
//     expect(await dl.fileOf('mt', 'model_int4.onnx.data').length(), payload.length);

//     await dl.dispose();
//     await srv.stop();
  });

  test('停滞按 maxRetries 重开，超限才回落', () async {
    // ⚠️ 旧规格，已按 20 号问题 C 作废：iOS 后台会话**没有 Range**，停滞重投
    // = 每次从 0 开始，900 MB 永远下不完。现状是「只记账、继续等」。
    // 24 小时必达改由 `BgSession` 原生重投 + `resumeData` 承接（23 号问题 D，
    // 安卓侧对应 DownloadManager）。新机制落定后由 download_recover_test 与
    // iOS 原生用例覆盖，这里跳过而不是删掉，保留可追溯的判断依据。
    markTestSkipped('iOS 后台停滞回落已作废（20 号问题 C / 23 号问题 D）');
    return;

//     final payload = List<int>.generate(64 * 1024, (i) => (i * 7) % 253);
//     final srv = await _Srv.start({'w.bin': payload});

//     final dl = ModelDownloader(
//       rootDir: tmp,
//       bgTransfer: NativeBgTransfer(),
//       stallTimeout: const Duration(milliseconds: 150),
//       maxRetries: 1,
//     );
//     dl.upsert(DlTask(id: 'mt', url: srv.manifestUri, sha256: null, totalBytes: 0));
//     await dl.start('mt');

//     final end = await dl.changes
//         .firstWhere((t) => t.state == DlState.done || t.failedOnce)
//         .timeout(const Duration(seconds: 30));

//     expect(bg.enqueued.length, 2, reason: '首次 + 重试一次');
//     expect(end.state, DlState.done);

//     await dl.dispose();
//     await srv.stop();
  });

  test('快照还在涨时不判死，停了才判死（后台冻住不误杀）', () async {
    // ⚠️ 旧规格，已按 20 号问题 C 作废：iOS 后台会话**没有 Range**，停滞重投
    // = 每次从 0 开始，900 MB 永远下不完。现状是「只记账、继续等」。
    // 24 小时必达改由 `BgSession` 原生重投 + `resumeData` 承接（23 号问题 D，
    // 安卓侧对应 DownloadManager）。新机制落定后由 download_recover_test 与
    // iOS 原生用例覆盖，这里跳过而不是删掉，保留可追溯的判断依据。
    markTestSkipped('iOS 后台停滞回落已作废（20 号问题 C / 23 号问题 D）');
    return;

//     // App 在后台时 Dart 整个被冻住：事件处理不到，`lastMoveAt` 会假性过期。
//     // 只凭它就 cancel，会把一条健康的下载误杀 —— 所以判死前必须拉 bgState 对真值。
//     final payload = List<int>.generate(96 * 1024, (i) => (i * 5) % 251);
//     final srv = await _Srv.start({'model_int4.onnx.data': payload});

//     final started = DateTime.now();
//     var fake = 0;
//     bg.liveDone = (_) {
//       // 前 2.5 s 每次探测涨 4 MB（远超 stallTimeout=1.5s），之后冻结。
//       if (DateTime.now().difference(started) <
//           const Duration(milliseconds: 2500)) {
//         fake += 4 * 1024 * 1024;
//       }
//       return fake;
//     };

//     final dl = ModelDownloader(
//       rootDir: tmp,
//       bgTransfer: NativeBgTransfer(),
//       stallTimeout: const Duration(milliseconds: 1500),
//       maxRetries: 0,
//     );
//     dl.upsert(DlTask(id: 'mt', url: srv.manifestUri, sha256: null, totalBytes: 0));
//     await dl.start('mt');

//     final end = await dl.changes
//         .firstWhere((t) => t.state == DlState.done || t.failedOnce)
//         .timeout(const Duration(seconds: 30));

//     expect(bg.snapshots, greaterThanOrEqualTo(2),
//         reason: '判死之前必须先探过原生真值');
//     expect(end.state, DlState.done);

//     await dl.dispose();
//     await srv.stop();
  });
}
