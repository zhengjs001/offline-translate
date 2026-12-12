import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';

/// 断流（half-open connection）的回归测试。
///
/// 真机现场：1.1 GB 的 ASR 包下到 17 MB 后进度彻底不动，通知栏卡在 2%，
/// 页面停在「下载中」，**不报错、不重试、也不结束**。原因是 `HttpClient`
/// 默认没有读超时，服务器 / VPN / CDN 静默丢弃连接时 `await for (resp)`
/// 会永久挂起。这组用例把那个现场固定下来。
void main() {
  late Directory dir;
  late HttpServer server;
  late ModelDownloader dl;

  final payload = List<int>.generate(200 * 1024, (i) => i % 251);
  final sha = sha256.convert(payload).toString();

  /// 第几次取文件。第一次故意「发了半截就装死」。
  var fileRequests = 0;

  /// 第一次连接被挂住后，别让它拖住测试收尾。
  final hang = Completer<void>();

  Uri manifestUri() =>
      Uri.parse('http://${server.address.host}:${server.port}/manifest.json');

  setUp(() async {
    fileRequests = 0;
    dir = await Directory.systemTemp.createTemp('dlstall');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final res = req.response;
      if (req.uri.path == '/manifest.json') {
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'packageId': 'asr.qwen3-asr-0.6b',
            'version': '1.0.0',
            'files': [
              {'path': 'big.bin', 'size': payload.length, 'sha256': sha},
            ],
          }),
        );
        await res.close();
        return;
      }

      fileRequests++;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final from = range == null
          ? 0
          : int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);

      if (fileRequests == 1) {
        // 声明完整长度，只发 60 KB，然后既不关连接也不再发一个字节。
        // 这正是 half-open：客户端读到 60 KB 之后就再也没有事件。
        res.statusCode = from > 0 ? HttpStatus.partialContent : HttpStatus.ok;
        res.headers.contentLength = payload.length - from;
        res.add(payload.sublist(from, from + 60 * 1024));
        await res.flush();
        await hang.future; // 永不完成
        return;
      }

      // 第二次（续传）：按 Range 把剩下的发完。
      res.statusCode = HttpStatus.partialContent;
      res.headers.contentLength = payload.length - from;
      res.add(payload.sublist(from));
      await res.close();
    });

    dl = ModelDownloader(
      rootDir: dir,
      // 生产是 30 秒；测试缩短到 300ms，否则一条用例要等半分钟。
      stallTimeout: const Duration(milliseconds: 300),
      maxRetries: 2,
    );
    dl.upsert(
      DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: manifestUri(),
        sha256: null,
        totalBytes: 0,
      ),
    );
  });

  tearDown(() async {
    if (!hang.isCompleted) hang.complete();
    await dl.dispose();
    await server.close(force: true);
    // Windows 上刚 dispose 的下载器可能还攥着 .part 文件句柄，删目录会报
    // “目录不是空的”（errno 145）。重试几次即可 —— 这是清理时序问题，
    // 不是被测逻辑的问题，别让它随机把全量回归打红。
    for (var i = 0; i < 5; i++) {
      try {
        await dir.delete(recursive: true);
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('连接静默挂住时不会永久卡死：超时后自动续传完成', () async {
    dl.start('asr.qwen3-asr-0.6b');

    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      final t = dl.task('asr.qwen3-asr-0.6b')!;
      if (t.state == DlState.done || t.state == DlState.failed) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    final t = dl.task('asr.qwen3-asr-0.6b')!;
    expect(t.state, DlState.done, reason: '断流后应自动重试并完成，错误码=${t.error}');
    expect(fileRequests, greaterThanOrEqualTo(2), reason: '必须重新发起请求');
    expect(
      await dl.fileOf('asr.qwen3-asr-0.6b', 'big.bin').length(),
      payload.length,
    );
  });

  test('重试耗尽才判失败，错误码标明是断流', () async {
    // 让每次请求都只发一小段就装死：重试必然全部落空。
    final stuck = ModelDownloader(
      rootDir: dir,
      stallTimeout: const Duration(milliseconds: 200),
      maxRetries: 1,
    );
    final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server2.listen((req) async {
      final res = req.response;
      if (req.uri.path == '/manifest.json') {
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'packageId': 'asr.qwen3-asr-0.6b',
            'version': '1.0.0',
            'files': [
              {'path': 'big.bin', 'size': payload.length, 'sha256': sha},
            ],
          }),
        );
        await res.close();
        return;
      }
      res.headers.contentLength = payload.length;
      res.add(payload.sublist(0, 1024));
      await res.flush();
      await hang.future;
    });

    stuck.upsert(
      DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: Uri.parse(
          'http://${server2.address.host}:${server2.port}/manifest.json',
        ),
        sha256: null,
        totalBytes: 0,
      ),
    );
    stuck.start('asr.qwen3-asr-0.6b');

    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      final t = stuck.task('asr.qwen3-asr-0.6b')!;
      if (t.failedOnce || t.state == DlState.done) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    final t = stuck.task('asr.qwen3-asr-0.6b')!;
    // 重试用尽 = 归位「可续传的 paused」，错误码仍标明是断流。
    expect(t.state, DlState.paused);
    expect(t.failedOnce, isTrue);
    expect(t.error, 'stall');

    await stuck.dispose();
    await server2.close(force: true);
  });

  test('AppState 的进度直读引擎，事件漏送也不会停在 0%', () async {
    final state = AppState();
    await state.attachDownloader(dl, idMap: {'asr': 'asr.qwen3-asr-0.6b'});
    state.startDownload('asr');
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final t = dl.task('asr.qwen3-asr-0.6b')!;
    // 不管流事件有没有送到，百分比都必须跟体积一致 —— 这是用户报的
    // 「17 MB / 1.1 GB 却显示 0%」的根因。
    expect(state.progress('asr'), closeTo(t.progress * 100, 0.001));
  });
}
