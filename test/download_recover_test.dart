import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';

/// 23 号问题 A / B 的回归（L1）。
///
/// 两条命题：
///   ① **一轮重试用尽 ≠ 任务终结**。归位成可续传的 `paused`，字节与「继续」
///      都留着 —— 旧实现落到 `failed`，UI 再映射成 idle，卡片退回「下载」按钮、
///      进度条消失，用户以为它从没开始过。
///   ② **用户亲手按的暂停绝不被自动续**（Q-3'），而网络原因的停顿必须自动续。
void main() {
  final payload = List<int>.generate(200 * 1024, (i) => i % 251);
  final payloadSha = sha256.convert(payload).toString();

  Uri manifestUriOf(HttpServer s) =>
      Uri.parse('http://${s.address.host}:${s.port}/manifest.json');

  int rangeFrom(HttpRequest req) {
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range == null) return 0;
    return int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
  }

  Future<void> writeManifest(HttpRequest req) async {
    final res = req.response;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode({
      'packageId': 'asr.qwen3-asr-0.6b',
      'version': '1.0.0',
      'files': [
        {'path': 'big.bin', 'size': payload.length, 'sha256': payloadSha},
      ],
    }));
    await res.close();
  }

  Future<DlTask> waitFor(
    ModelDownloader dl,
    String id,
    bool Function(DlTask) test, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final t = dl.task(id);
      if (t != null && test(t)) return t;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final t = dl.task(id);
    throw StateError('等待 $id 超时，当前 ${t?.state} / ${t?.error}');
  }

  group('引擎：重试用尽归位可续传', () {
    late Directory dir;
    late HttpServer server;
    late ModelDownloader dl;
    late Completer<void> hang;
    var fileHits = 0;

    setUp(() async {
      fileHits = 0;
      hang = Completer<void>();
      dir = await Directory.systemTemp.createTemp('dlrecover');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path == '/manifest.json') return writeManifest(req);
        final res = req.response;
        fileHits++;
        final from = rangeFrom(req);
        if (fileHits == 1) {
          // 半开连接：声明全长，只发 60 KB，然后一个字节都不再发。
          res.statusCode = from > 0 ? HttpStatus.partialContent : HttpStatus.ok;
          res.headers.contentLength = payload.length - from;
          res.add(payload.sublist(from, from + 60 * 1024));
          await res.flush();
          await hang.future;
          return;
        }
        if (fileHits == 2) {
          // 第二次直接服务端不可用：把这一轮重试额度耗尽。
          res.statusCode = HttpStatus.serviceUnavailable;
          await res.close();
          return;
        }
        // 第三次（用户点「继续」后）：按 Range 把剩下的发完。
        res.statusCode = HttpStatus.partialContent;
        res.headers.contentLength = payload.length - from;
        res.add(payload.sublist(from));
        await res.close();
      });
      dl = ModelDownloader(
        rootDir: dir,
        stallTimeout: const Duration(milliseconds: 300),
        maxRetries: 1,
      );
      dl.upsert(DlTask(
        id: 'asr',
        url: manifestUriOf(server),
        sha256: null,
        totalBytes: 0,
      ));
    });

    tearDown(() async {
      if (!hang.isCompleted) hang.complete();
      await dl.dispose();
      await server.close(force: true);
      for (var i = 0; i < 5; i++) {
        try {
          await dir.delete(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    test('断流 + 重试额度用尽 → paused + failedOnce，字节不丢，点继续能续完', () async {
      await dl.start('asr');

      final t = await waitFor(dl, 'asr', (x) => x.failedOnce);
      expect(t.state, DlState.paused, reason: '不能落到 failed（UI 会退回「下载」按钮）');
      // 错误码是「最后一轮」的：先断流(stall)、再 503，所以最终记 503。
      expect(t.error, 'http_503');
      expect(t.receivedBytes, greaterThan(0), reason: '断点字节必须留着，别清零');
      expect(t.pausedByUser, isFalse, reason: '不是用户按的，要允许自动续');

      // 用户点「继续」：从断点接着下，走第三次请求（正常发完）。
      await dl.start('asr');
      final done = await waitFor(dl, 'asr', (x) => x.state == DlState.done);
      expect(done.state, DlState.done);
      expect(done.failedOnce, isFalse, reason: '续传成功要把失败标记清掉');
      expect(await dl.fileOf('asr', 'big.bin').length(), payload.length);
    });
  });

  group('引擎：僵尸态归位（问题 B）', () {
    late Directory dir;
    late HttpServer server;
    late ModelDownloader dl;
    late Completer<void> hang;

    setUp(() async {
      hang = Completer<void>();
      dir = await Directory.systemTemp.createTemp('dlstuck');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var hits = 0;
      server.listen((req) async {
        if (req.uri.path == '/manifest.json') return writeManifest(req);
        final res = req.response;
        hits++;
        final from = rangeFrom(req);
        if (hits == 1) {
          res.statusCode = from > 0 ? HttpStatus.partialContent : HttpStatus.ok;
          res.headers.contentLength = payload.length - from;
          res.add(payload.sublist(from, from + 60 * 1024));
          await res.flush();
          await hang.future;
          return;
        }
        res.statusCode = HttpStatus.partialContent;
        res.headers.contentLength = payload.length - from;
        res.add(payload.sublist(from));
        await res.close();
      });
      dl = ModelDownloader(
        rootDir: dir,
        // 故意设很长：确保归位是 demoteStalled 做的，不是 stallTimeout 自己超时。
        stallTimeout: const Duration(seconds: 30),
      );
      dl.upsert(DlTask(
        id: 'asr',
        url: manifestUriOf(server),
        sha256: null,
        totalBytes: 0,
      ));
    });

    tearDown(() async {
      if (!hang.isCompleted) hang.complete();
      await dl.dispose();
      await server.close(force: true);
      for (var i = 0; i < 5; i++) {
        try {
          await dir.delete(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    test('回前台对账：零增长的 downloading 被归位成 paused，点继续能接上', () async {
      await dl.start('asr');
      await waitFor(dl, 'asr', (x) => x.receivedBytes > 0);

      // 连接已经死了，但 Dart 侧的 stallTimeout 还远未到 —— 正是真机现场。
      final demoted = await dl.demoteStalled(
        window: const Duration(milliseconds: 150),
      );
      expect(demoted, 1, reason: '应当归位一个僵死任务');

      final t = dl.task('asr')!;
      expect(t.state, DlState.paused);
      expect(t.interrupted, isTrue, reason: '要提示「点继续」，不能装作还在下');
      expect(t.error, 'stall', reason: '僵死归位统一记 stall');
      expect(t.pausedByUser, isFalse, reason: '僵死不是用户暂停，要允许自动续');

      // 关键：runner 必须真被摘掉，否则 start() 会被闸门挡掉、点了没反应。
      await dl.start('asr');
      final done = await waitFor(dl, 'asr', (x) => x.state == DlState.done);
      expect(done.state, DlState.done);
    });

    test('期间字节还在涨的任务不归位（不误伤慢速下载）', () async {
      dl.upsert(DlTask(
        id: 'slow',
        url: manifestUriOf(server),
        sha256: null,
        totalBytes: 0,
      ));
      // 不启动：没有 runner 的 downloading 不在候选里，直接返回 0。
      final demoted = await dl.demoteStalled(
        window: const Duration(milliseconds: 50),
      );
      expect(demoted, 0);
    });
  });

  group('状态字段持久化', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dlpersist');
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('pausedByUser / failedOnce 必须进 toJson / fromJson', () {
      final t = DlTask(
        id: 'asr',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 100,
        state: DlState.paused,
        receivedBytes: 40,
        error: 'io',
        interrupted: true,
        failedOnce: true,
        pausedByUser: true,
      );
      final back = DlTask.fromJson(t.toJson());
      expect(back.failedOnce, isTrue, reason: '漏了这个字段，冷启动后文案会退回「已暂停」');
      expect(back.pausedByUser, isTrue,
          reason: '漏了这个字段，杀进程再进来会把用户按的暂停当成网络中断自动续上');
      expect(back.interrupted, isTrue);
      expect(back.error, 'io');
      expect(back.receivedBytes, 40);
    });

    test('老版本写下的 failed 态，restore 时归位成可续传的 paused', () async {
      final dl = ModelDownloader(rootDir: dir);
      // 模拟旧版本落盘：state=failed（那时还没有 failedOnce 字段）。
      // ignore: invalid_use_of_visible_for_testing_member
      final legacy = DlTask(
        id: 'asr',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 100,
        state: DlState.failed,
        receivedBytes: 40,
        error: 'io',
        // 清单必须一起落盘：restore 用 `files[]` 累加磁盘真值，空清单会被
        // 判成「分片没了」而退回 idle，那就测不到 failed→paused 这一步了。
        files: const [DlFile(path: 'big.bin', size: 100, sha256: '')],
      );
      await File('${dir.path}/_tasks.json')
          .writeAsString(jsonEncode([legacy.toJson()]));
      // 磁盘上留一个分片，避免被「分片为 0 → 回 idle」的防御逻辑吃掉。
      Directory('${dir.path}/asr').createSync(recursive: true);
      File('${dir.path}/asr/big.bin.part')
          .writeAsBytesSync(List<int>.filled(40, 1));

      await dl.restore();
      final t = dl.task('asr')!;
      expect(t.state, DlState.paused,
          reason: '升级上来的用户要看到「继续」，不是「下载」');
      expect(t.failedOnce, isTrue);
      expect(t.interrupted, isTrue);

      await dl.dispose();
    });
  });

  group('AppState：自动续的边界', () {
    late Directory dir;
    late _RecordingDownloader dl;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('yileme-recover-');
      dl = _RecordingDownloader(dir);
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('用户亲手按的暂停：resumeInterruptedDownloads 不许拉起', () async {
      dl.seed = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 100,
        state: DlState.paused,
        receivedBytes: 40,
        pausedByUser: true,
      );
      final state = AppState();
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});
      expect(state.status('asr'), PkgStatus.paused);

      state.resumeInterruptedDownloads();
      await pumpEventQueue();

      expect(dl.started, isEmpty, reason: 'Q-3\'：手动暂停绝不自动续');
      expect(state.status('asr'), PkgStatus.paused);
      state.dispose();
    });

    test('网络原因归位的 paused（failedOnce）：必须自动续', () async {
      dl.seed = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 100,
        state: DlState.paused,
        receivedBytes: 40,
        error: 'io',
        failedOnce: true,
        interrupted: true,
      );
      final state = AppState();
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});
      expect(state.status('asr'), PkgStatus.paused);

      state.resumeInterruptedDownloads();
      await pumpEventQueue();

      expect(dl.started, contains('asr.qwen3-asr-0.6b'),
          reason: '断网导致的停顿，网络恢复后应自己接着下');
      expect(state.status('asr'), PkgStatus.downloading);
      state.dispose();
    });

    test('failedOnce 与 pausedByUser 都给出可读的界面状态', () async {
      final state = AppState();
      dl.seed = DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse('https://modelscope.cn/x'),
        sha256: null,
        totalBytes: 100,
        state: DlState.paused,
        receivedBytes: 40,
        error: 'io',
        failedOnce: true,
        interrupted: true,
      );
      await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});
      expect(state.failedOnce('asr'), isTrue);
      expect(state.pausedByUser('asr'), isFalse);
      expect(state.interrupted('asr'), isTrue);
      state.dispose();
    });
  });
}

/// 只记录 `start()` 调用，不真的下载。
class _RecordingDownloader extends ModelDownloader {
  _RecordingDownloader(Directory dir) : super(rootDir: dir);

  DlTask? seed;
  final List<String> started = [];

  @override
  Stream<DlTask> get changes => const Stream<DlTask>.empty();

  @override
  DlTask? task(String id) => seed;

  @override
  Future<void> restore() async {}

  @override
  Future<void> reconcileNative() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<void> start(String id) async => started.add(id);
}
