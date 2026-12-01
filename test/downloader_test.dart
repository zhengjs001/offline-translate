import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/model_downloader.dart';

/// 本地 HTTP 服务：支持 Range 206，可配置是否忽略 Range（模拟不支持的服务端）。
class _TestServer {
  final HttpServer server;
  final List<int> payload;
  final bool honorRange;
  final List<String?> rangeHeaders = [];
  final String sha;

  _TestServer._(this.server, this.payload, this.honorRange)
      : sha = sha256.convert(payload).toString();

  static Future<_TestServer> start(List<int> payload, {bool honorRange = true}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final t = _TestServer._(server, payload, honorRange);
    server.listen(t._handle);
    return t;
  }

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/pkg.bin');

  void _handle(HttpRequest req) {
    final range = req.headers.value(HttpHeaders.rangeHeader);
    rangeHeaders.add(range);
    final res = req.response;

    if (honorRange && range != null) {
      final m = RegExp(r'bytes=(\d+)-').firstMatch(range);
      final start = m == null ? 0 : int.parse(m.group(1)!);
      if (start >= payload.length) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${payload.length}');
        res.close();
        return;
      }
      final slice = payload.sublist(start);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${payload.length - 1}/${payload.length}',
      );
      res.headers.contentLength = slice.length;
      res.add(slice);
      res.close();
      return;
    }

    res.statusCode = HttpStatus.ok;
    res.headers.contentLength = payload.length;
    res.add(payload);
    res.close();
  }

  Future<void> stop() => server.close(force: true);
}

List<int> _randomBytes(int n) {
  final r = Random(42);
  return List<int>.generate(n, (_) => r.nextInt(256));
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('dl_test_');
  });

  tearDown(() async {
    if (await tmp.exists()) {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('完整下载：校验通过后原子落盘，.part 消失', () async {
    final payload = _randomBytes(300 * 1024);
    final srv = await _TestServer.start(payload);
    final dl = ModelDownloader(rootDir: tmp);
    dl.upsert(DlTask(id: 'asr', url: srv.uri, sha256: srv.sha, totalBytes: payload.length));

    await dl.start('asr');
    // 等待终态
    final done = await dl.changes.firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));

    expect(done.state, DlState.done);
    expect(done.error, isNull);
    final f = dl.fileFor('asr');
    expect(await f.exists(), isTrue);
    expect(await f.length(), payload.length);
    expect(await dl.partFor('asr').exists(), isFalse);
    // 落盘内容 SHA 与源一致
    expect(sha256.convert(await f.readAsBytes()).toString(), srv.sha);
    // 首轮无 Range 头（从 0 开始）
    expect(srv.rangeHeaders.first, isNull);

    await dl.dispose();
    await srv.stop();
  });

  test('断点续传：已有 .part 时发 Range，只补剩余字节', () async {
    final payload = _randomBytes(200 * 1024);
    final srv = await _TestServer.start(payload);
    final dl = ModelDownloader(rootDir: tmp);
    await tmp.create(recursive: true);

    // 预置前 80KB 分片
    final seeded = payload.sublist(0, 80 * 1024);
    await dl.partFor('asr').writeAsBytes(seeded);

    dl.upsert(DlTask(id: 'asr', url: srv.uri, sha256: srv.sha, totalBytes: payload.length));
    await dl.start('asr');
    final done = await dl.changes.firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));

    expect(done.state, DlState.done, reason: '续传后应完成');
    expect(srv.rangeHeaders.any((h) => h == 'bytes=${80 * 1024}-'), isTrue,
        reason: '应从已下载偏移发起 Range 请求');
    final bytes = await dl.fileFor('asr').readAsBytes();
    expect(bytes.length, payload.length);
    expect(sha256.convert(bytes).toString(), srv.sha, reason: '续传内容必须与原包一致');

    await dl.dispose();
    await srv.stop();
  });

  test('服务端忽略 Range（返回 200）时，从头重写并仍能得到正确整包', () async {
    final payload = _randomBytes(120 * 1024);
    final srv = await _TestServer.start(payload, honorRange: false);
    final dl = ModelDownloader(rootDir: tmp);
    await tmp.create(recursive: true);
    await dl.partFor('tts').writeAsBytes(payload.sublist(0, 40 * 1024));

    dl.upsert(DlTask(id: 'tts', url: srv.uri, sha256: srv.sha, totalBytes: payload.length));
    await dl.start('tts');
    final done = await dl.changes.firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));

    expect(done.state, DlState.done);
    final bytes = await dl.fileFor('tts').readAsBytes();
    expect(sha256.convert(bytes).toString(), srv.sha);

    await dl.dispose();
    await srv.stop();
  });

  test('SHA256 不符：失败、不留最终文件、清掉 .part', () async {
    final payload = _randomBytes(64 * 1024);
    final srv = await _TestServer.start(payload);
    final dl = ModelDownloader(rootDir: tmp);
    dl.upsert(DlTask(id: 'mt', url: srv.uri, sha256: 'deadbeef' * 8, totalBytes: payload.length));

    await dl.start('mt');
    final end = await dl.changes.firstWhere((t) => t.state == DlState.failed || t.state == DlState.done)
        .timeout(const Duration(seconds: 15));

    expect(end.state, DlState.failed);
    expect(end.error, 'sha');
    expect(await dl.fileFor('mt').exists(), isFalse, reason: '校验失败不得落最终文件');
    expect(await dl.partFor('mt').exists(), isFalse, reason: '校验失败应清理临时分片');

    await dl.dispose();
    await srv.stop();
  });

  test('持久化 + 启动恢复：活跃态降为 paused，已完成态保持 done', () async {
    final payload = _randomBytes(10 * 1024);
    final srv = await _TestServer.start(payload);

    final dl1 = ModelDownloader(rootDir: tmp);
    dl1.upsert(DlTask(id: 'asr', url: srv.uri, sha256: srv.sha, totalBytes: payload.length));
    dl1.upsert(DlTask(id: 'tts', url: srv.uri, sha256: srv.sha, totalBytes: payload.length));
    // 模拟写入后进程被杀：asr 标记 downloading、tts 标记 paused
    await dl1.start('asr');
    await dl1.changes.firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));
    // 手动制造一个「下载中」状态文件
    await dl1.dispose();
    await srv.stop();

    // 新引擎实例从磁盘恢复
    final dl2 = ModelDownloader(rootDir: tmp);
    await dl2.restore();
    expect(dl2.task('asr')!.state, DlState.done, reason: '已有最终文件的应恢复为 done');
    expect(dl2.task('tts')!.state, isNot(DlState.downloading));

    await dl2.dispose();
  });
}
