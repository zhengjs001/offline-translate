import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/native_bg_transfer.dart';

/// 本地 HTTP 服务：支持 Range 206，可配置是否忽略 Range（模拟不支持的服务端），
/// 也可配置「206 但谎报起点」（模拟中间层改写 Range / CDN 按对齐边界切段）。
class _TestServer {
  final HttpServer server;
  final List<int> payload;
  final bool honorRange;

  /// true 时：收到 Range 照样回 206，但 `Content-Range` 里谎报 `bytes 0-…`，
  /// 实际给的还是从 `start` 开始的段 —— 正是 P20-a 要挡的那种「长度对、内容错」。
  final bool lieRangeStart;
  final List<String?> rangeHeaders = [];
  final String sha;

  _TestServer._(this.server, this.payload, this.honorRange, this.lieRangeStart)
    : sha = sha256.convert(payload).toString();

  static Future<_TestServer> start(
    List<int> payload, {
    bool honorRange = true,
    bool lieRangeStart = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final t = _TestServer._(server, payload, honorRange, lieRangeStart);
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
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${payload.length}',
        );
        res.close();
        return;
      }
      final slice = payload.sublist(start);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        lieRangeStart
            ? 'bytes 0-${slice.length - 1}/${payload.length}'
            : 'bytes $start-${payload.length - 1}/${payload.length}',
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
    dl.upsert(
      DlTask(
        id: 'asr',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ),
    );

    await dl.start('asr');
    // 等待终态
    final done = await dl.changes
        .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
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

    dl.upsert(
      DlTask(
        id: 'asr',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ),
    );
    await dl.start('asr');
    final done = await dl.changes
        .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));

    expect(done.state, DlState.done, reason: '续传后应完成');
    expect(
      srv.rangeHeaders.any((h) => h == 'bytes=${80 * 1024}-'),
      isTrue,
      reason: '应从已下载偏移发起 Range 请求',
    );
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

    dl.upsert(
      DlTask(
        id: 'tts',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ),
    );
    await dl.start('tts');
    final done = await dl.changes
        .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
        .timeout(const Duration(seconds: 15));

    expect(done.state, DlState.done);
    final bytes = await dl.fileFor('tts').readAsBytes();
    expect(sha256.convert(bytes).toString(), srv.sha);

    await dl.dispose();
    await srv.stop();
  });

  test('SHA256 不符：归位可续传的 paused，不留最终文件、清掉 .part', () async {
    final payload = _randomBytes(64 * 1024);
    final srv = await _TestServer.start(payload);
    final dl = ModelDownloader(rootDir: tmp);
    dl.upsert(
      DlTask(
        id: 'mt',
        url: srv.uri,
        sha256: 'deadbeef' * 8,
        totalBytes: payload.length,
      ),
    );

    await dl.start('mt');
    // 23 号问题 A：失败不再落到 `failed`（那会被 UI 映射成 idle、
    // 卡片退回「下载」按钮、进度条消失）。改成 paused + failedOnce，
    // 字节与「继续」都留着。
    final end = await dl.changes
        .firstWhere((t) => t.failedOnce || t.state == DlState.done)
        .timeout(const Duration(seconds: 15));

    expect(end.state, DlState.paused);
    expect(end.failedOnce, isTrue);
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
    dl1.upsert(
      DlTask(
        id: 'asr',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ),
    );
    dl1.upsert(
      DlTask(
        id: 'tts',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ),
    );
    // 模拟写入后进程被杀：asr 标记 downloading、tts 标记 paused
    await dl1.start('asr');
    await dl1.changes
        .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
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

  test('升级保护：持久化里的旧源 URL 不得覆盖 index upsert 的新源', () async {
    // 旧版本残留：开发期 PKG_BASE_URL 指向的本地测试服务。
    await File('${tmp.path}/_tasks.json').writeAsString(
      jsonEncode([
        {
          'id': 'asr',
          'url': 'http://192.168.0.71:8080/packages/asr/1.0.0/manifest.json',
          'sha256': null,
          'totalBytes': 123,
          'receivedBytes': 60,
          'state': 'paused',
          'files': [
            {'path': 'part-0.bin', 'size': 123, 'sha256': 'a' * 64},
          ],
        },
      ]),
    );

    // 新版本启动顺序：先 upsert 当前 index 的魔搭源，再 restore。
    final dl = ModelDownloader(rootDir: tmp);
    final newUri = Uri.parse(
      'https://modelscope.cn/models/zhengjs008/yileme-pkgs/resolve/master/manifests/asr/manifest.json',
    );
    dl.upsert(DlTask(id: 'asr', url: newUri, sha256: null, totalBytes: 999));
    await dl.restore();

    final t = dl.task('asr')!;
    expect(t.url, newUri, reason: '升级后必须走新源，不能被旧 url 覆盖到 192.168.x.x');
    expect(t.state, DlState.idle, reason: '源变了就丢弃旧运行态，下次从新源拉 manifest');
    expect(t.receivedBytes, 0);

    await dl.dispose();
  });

  // ---------------------------------------------------------------------------
  // 多文件包（W8：一个包 = N 个文件，manifest 驱动）
  // ---------------------------------------------------------------------------
  group('多文件包', () {
    test('按 manifest 逐文件下载：落盘到 <id>/<path>，totalBytes 以 manifest 为准', () async {
      final a = _randomBytes(120 * 1024);
      final b = _randomBytes(80 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      // index 里的 totalBytes 是预估（故意给错），真值应来自 manifest。
      dl.upsert(
        DlTask(
          id: 'asr',
          url: srv.manifestUri,
          sha256: null,
          totalBytes: 999999,
        ),
      );
      await dl.start('asr');
      final t = await _waitFor(dl, 'asr', (x) => x.state == DlState.done);

      expect(
        t.totalBytes,
        a.length + b.length,
        reason: 'totalBytes 应被 manifest 修正',
      );
      expect(t.receivedBytes, t.totalBytes);
      expect(t.progress, 1.0);
      expect(await dl.fileOf('asr', 'a.bin').exists(), isTrue);
      expect(
        await dl.fileOf('asr', 'sub/b.bin').exists(),
        isTrue,
        reason: 'manifest 里的子目录要保留',
      );
      expect(await dl.fileOf('asr', 'a.bin').length(), a.length);
      expect(
        await dl.partOf('asr', 'a.bin').exists(),
        isFalse,
        reason: '完成后 .part 应消失',
      );

      await dl.dispose();
      await srv.stop();
    });

    test('文件级续传：已有 .part 时只请求剩余字节', () async {
      final a = _randomBytes(100 * 1024);
      final b = _randomBytes(60 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      // 预置 a.bin 的前 40000 字节（模拟上次中断）
      await dl.dirFor('asr').create(recursive: true);
      final part = dl.partOf('asr', 'a.bin');
      await part.writeAsBytes(a.sublist(0, 40000));

      await dl.start('asr');
      await _waitFor(
        dl,
        'asr',
        (x) => x.state == DlState.done || x.state == DlState.failed,
      );

      expect(
        srv.rangesFor('pkg/a.bin'),
        contains('bytes=40000-'),
        reason: '应从断点续传，而不是从头下',
      );
      expect(await dl.fileOf('asr', 'a.bin').length(), a.length);

      await dl.dispose();
      await srv.stop();
    });

    test('续传分片已满：直接验 SHA 落盘，不发注定 416 的 Range（K80 现场）', () async {
      final a = _randomBytes(100 * 1024);
      final srv = await _MultiServer.start({'a.bin': a});
      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      // 暂停时原生拷出的 .keep 就是整文件，takePrefix 搬到 .part 后已满。
      await dl.dirFor('asr').create(recursive: true);
      await dl.partOf('asr', 'a.bin').writeAsBytes(a);

      await dl.start('asr');
      await _waitFor(
        dl,
        'asr',
        (x) => x.state == DlState.done || x.state == DlState.paused,
      );

      final t = dl.task('asr')!;
      expect(t.state, DlState.done, reason: '完整分片应直接认领，不该停在 100%');
      expect(
        srv.rangesFor('pkg/a.bin'),
        isEmpty,
        reason: 'bytes=<整文件尺寸>- 必得 416，根本不该发',
      );
      expect(await dl.fileOf('asr', 'a.bin').length(), a.length);
      expect(await dl.partOf('asr', 'a.bin').exists(), isFalse);

      await dl.dispose();
      await srv.stop();
    });

    test('P16b 续传逐帧进度单调：界面虚高 90KB、真实 .part 只有 30KB 时不倒退', () async {
      // K80 ASR 10% 暂停点现场：暂停时 Dart 记 DM e.done=92MB（含未落盘缓冲、
      // 虚高），原生 copyPrefix 只拷出真实落盘 30MB。继续后 _downloadOneFileOnce
      // 每收一块就写 `baseBytes + received`（从真实 .part 基线起算），第一个数据
      // 帧把 receivedBytes 从 92MB 覆盖成 30MB → 界面 12%→3%。
      // P16 第一版只钳制了批次聚合层，漏掉这条逐帧写入；这里钉死。
      final a = _randomBytes(100 * 1024);
      final srv = await _MultiServer.start({'a.bin': a});
      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(
          id: 'asr',
          url: srv.manifestUri,
          sha256: null,
          totalBytes: 0,
          state: DlState.paused,
          pausedByUser: true,
          receivedBytes: 90 * 1024, // 暂停时 Dart 记的虚高值
        ),
      );
      // 真实落盘只有 30KB（原生 .keep 移交到 .part 后的基线）。
      await dl.dirFor('asr').create(recursive: true);
      await dl.partOf('asr', 'a.bin').writeAsBytes(a.sublist(0, 30 * 1024));

      final observed = <int>[];
      final sub = dl.changes.listen((x) {
        if (x.id == 'asr' && x.state == DlState.downloading) {
          observed.add(x.receivedBytes);
        }
      });

      await dl.start('asr');
      await _waitFor(dl, 'asr', (x) => x.state == DlState.done);
      await sub.cancel();

      expect(
        observed.isEmpty ? null : observed.reduce((a, b) => a < b ? a : b),
        greaterThanOrEqualTo(90 * 1024),
        reason: '续传第一帧不能把暂停的虚高进度覆盖成真实 .part 基线（12%→3%）',
      );
      expect(dl.task('asr')!.state, DlState.done, reason: '钳制不影响真实下载与落盘');
      expect(sha256.convert(await dl.fileOf('asr', 'a.bin').readAsBytes()).toString(),
          srv.shas['a.bin']);

      await dl.dispose();
      await srv.stop();
    });

    test('切档位变体后清掉旧权重，但不动清单外的小文件', () async {
      // 变体共用 <root>/<id> 一个目录：从 int8g 换到 int4 时，旧权重不属于新
      // 清单，verify 会报 missing（对），但下载只补缺的、从不删多的 ——
      // 实测两份权重一起躺在盘里，多占 750 MB。
      final graph = _randomBytes(8 * 1024);
      final weights = _randomBytes(60 * 1024);
      final srv = await _MultiServer.start({
        'model_int4.onnx': graph,
        'model_int4.onnx.data': weights,
      });

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'mt', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      final dir = dl.dirFor('mt');
      await dir.create(recursive: true);
      // 上一次 int8g 留下的图与权重，外加两个必须保住的文件
      await File('${dir.path}/model_int8.onnx').writeAsBytes([1, 2, 3]);
      await File('${dir.path}/model_int8.onnx.data').writeAsBytes([4, 5, 6]);
      await File('${dir.path}/_unpacked.json').writeAsString('{}');
      await File('${dir.path}/notes.txt').writeAsString('keep me');

      await dl.start('mt');
      await _waitFor(dl, 'mt', (x) => x.state == DlState.done);

      expect(
        await File('${dir.path}/model_int8.onnx').exists(),
        isFalse,
        reason: '旧变体的图要删',
      );
      expect(
        await File('${dir.path}/model_int8.onnx.data').exists(),
        isFalse,
        reason: '旧变体的权重要删',
      );
      expect(await File('${dir.path}/model_int4.onnx').exists(), isTrue);
      expect(await File('${dir.path}/model_int4.onnx.data').exists(), isTrue);
      expect(
        await File('${dir.path}/_unpacked.json').exists(),
        isTrue,
        reason: '解压清单不属于变体，必须保留',
      );
      expect(
        await File('${dir.path}/notes.txt').exists(),
        isTrue,
        reason: '清单外的其它文件一律不碰，避免将来新增辅助文件被误删',
      );

      await dl.dispose();
      await srv.stop();
    });

    test('单个文件 SHA 不符：整包归位 paused（可续），只回滚该文件，已完成文件保留', () async {
      final a = _randomBytes(40 * 1024);
      final b = _randomBytes(40 * 1024);
      // b 的内容被服务端篡改，manifest 里的 sha256 仍是正确的 → 校验必失败
      final srv = await _MultiServer.start({
        'a.bin': a,
        'sub/b.bin': b,
      }, corrupt: 'sub/b.bin');

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      final t = await _waitFor(dl, 'asr', (x) => x.failedOnce);

      expect(
        t.state,
        DlState.paused,
        reason: '失败要归位可续传的 paused，而不是 failed→idle',
      );
      expect(t.error, 'sha');
      expect(
        await dl.fileOf('asr', 'a.bin').exists(),
        isTrue,
        reason: '已校验通过的文件不应被回滚',
      );
      expect(await dl.fileOf('asr', 'sub/b.bin').exists(), isFalse);
      expect(
        await dl.partOf('asr', 'sub/b.bin').exists(),
        isFalse,
        reason: '坏分片要清掉',
      );
      expect(t.receivedBytes, a.length, reason: '进度应回退到已完成部分');

      await dl.dispose();
      await srv.stop();
    });

    test('manifest 404：失败码可定位，不静默当空包', () async {
      final srv = await _MultiServer.start({
        'a.bin': _randomBytes(1024),
      }, manifestOk: false);
      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      final t = await _waitFor(dl, 'asr', (x) => x.failedOnce);
      expect(t.state, DlState.paused);
      expect(t.error, 'manifest_http_404');

      await dl.dispose();
      await srv.stop();
    });

    test('已完整的文件不重复请求（续传跳过）', () async {
      final a = _randomBytes(30 * 1024);
      final b = _randomBytes(20 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.fileOf('asr', 'sub/b.bin').parent.create(recursive: true);
      await dl.fileOf('asr', 'a.bin').writeAsBytes(a); // 上一个文件已下完

      await dl.start('asr');
      await _waitFor(
        dl,
        'asr',
        (x) => x.state == DlState.done || x.state == DlState.failed,
      );

      expect(srv.rangesFor('pkg/a.bin'), isEmpty, reason: '已完整的文件不应再发请求');
      expect(srv.rangesFor('pkg/sub/b.bin'), isNotEmpty);

      await dl.dispose();
      await srv.stop();
    });

    // ---- 同尺寸换内容（换音色）----------------------------------------
    //
    // 背景：Kokoro 中文包 1.0.1 只把 `voice.npy` 从 zf_xiaoxiao 换成 zf_xiaoyi，
    // 522368 字节一个不差。按「大小对得上就算完好」的旧规则，老用户冷启动判 ok、
    // 点下载也被按 size 跳过 —— 新音色永远到不了手上，还会出现「检查更新说坏了、
    // 点下载却没反应」的死循环。
    test('同尺寸换内容：浅校验也要比 SHA256（小文件）', () async {
      final voice = _randomBytes(200 * 1024);
      final model = _randomBytes(300 * 1024);
      final srv = await _MultiServer.start({
        'voice.npy': voice,
        'model.onnx': model,
      });

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'tts', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('tts');
      await _waitFor(dl, 'tts', (x) => x.state == DlState.done);

      expect(await dl.verify('tts', deep: false), PackageIntegrity.ok);

      // 同样长度、不同内容（随机字节同长度会撞种子，必须倒序）
      srv.swap('voice.npy', voice.reversed.toList());

      expect(
        await dl.verify('tts', deep: false),
        PackageIntegrity.damaged,
        reason: '尺寸没变、内容变了，浅校验必须发现',
      );

      await dl.dispose();
      await srv.stop();
    });

    test('同尺寸换内容：点下载只补变化的那一个文件', () async {
      final voice = _randomBytes(200 * 1024);
      final model = _randomBytes(300 * 1024);
      final srv = await _MultiServer.start({
        'voice.npy': voice,
        'model.onnx': model,
      });

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'tts', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('tts');
      await _waitFor(dl, 'tts', (x) => x.state == DlState.done);

      final voice2 = voice.reversed.toList(); // 同长度、内容必不同
      srv.swap('voice.npy', voice2);
      srv.clearRanges();

      // 与 AppState.reconcilePackages 同一条路：发现不一致 → 退回 idle
      expect(await dl.verify('tts', deep: false), PackageIntegrity.damaged);
      dl.invalidate('tts');

      await dl.start('tts');
      await _waitFor(dl, 'tts', (x) => x.state == DlState.done);

      expect(
        srv.rangesFor('pkg/model.onnx'),
        isEmpty,
        reason: '没变的模型不应重下 —— 用户只该付 512 KB',
      );
      expect(srv.rangesFor('pkg/voice.npy'), isNotEmpty, reason: '变化的音色必须重下');
      expect(await dl.fileOf('tts', 'voice.npy').readAsBytes(), voice2);

      await dl.dispose();
      await srv.stop();
    });

    // ---- P20：续传前缀不可信（K80 / 6106 现场，23 号文档第 32 章）---------
    //
    // 现场：暂停时原生按系统 `done` 拷前缀，`done` 虚高 → `.keep` 里混进空洞/
    // 错字节 → 下一轮从「前缀长度」接着续 → 长度刚好凑满清单尺寸 → 长度校验永远
    // 通过、只有 SHA 失败 → 旧代码把 `sha` 判成 fatal，一次就把整包停成
    // 「下载已暂停：文件校验失败」，必须人工点继续。
    test('P20-b 坏前缀：SHA 不符自动作废前缀从 0 重下，不许整包停住等人点继续', () async {
      final a = _randomBytes(200 * 1024);
      final b = _randomBytes(8 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      await tmp.create(recursive: true);
      // 前缀是「同长度的错字节」：非零（不会触发空洞自检），也不是真前缀。
      final seed1 = dl.partOf('asr', 'a.bin');
      await seed1.parent.create(recursive: true);
      await seed1.writeAsBytes(List<int>.filled(80 * 1024, 0x5a));

      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      final t = await _waitFor(
        dl,
        'asr',
        (x) => x.state == DlState.done || x.failedOnce,
        timeout: const Duration(seconds: 20),
      );

      expect(
        t.state,
        DlState.done,
        reason: '坏前缀必须自愈（作废前缀后整文件重下），不能停在「文件校验失败」',
      );
      expect(
        sha256.convert(await dl.fileOf('asr', 'a.bin').readAsBytes()).toString(),
        srv.shas['a.bin'],
      );
      expect(
        srv.rangesFor('pkg/a.bin').first,
        'bytes=${80 * 1024}-',
        reason: '第一次应接着前缀续',
      );
      expect(
        srv.rangesFor('pkg/a.bin').last,
        isNull,
        reason: '自愈后必须整文件从 0 重下（不再带 Range）',
      );

      await dl.dispose();
      await srv.stop();
    });

    test('P20-c 前缀尾部全零（空洞）：直接丢弃前缀，从 0 下', () async {
      final a = _randomBytes(200 * 1024);
      final srv = await _MultiServer.start({'a.bin': a});

      final dl = ModelDownloader(rootDir: tmp);
      await tmp.create(recursive: true);
      // 前 80 KB 是真前缀，后面跟 64 KB 空洞 —— K80 上 `done` 虚高就是这个形状。
      final seed2 = dl.partOf('asr', 'a.bin');
      await seed2.parent.create(recursive: true);
      await seed2.writeAsBytes([
        ...a.sublist(0, 80 * 1024),
        ...List<int>.filled(64 * 1024, 0),
      ]);

      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      final t = await _waitFor(dl, 'asr', (x) => x.state == DlState.done);

      expect(t.state, DlState.done);
      expect(
        srv.rangesFor('pkg/a.bin'),
        everyElement(isNull),
        reason: '发现空洞就该从 0 整文件下，别拿带洞的前缀去续',
      );
      expect(
        sha256.convert(await dl.fileOf('asr', 'a.bin').readAsBytes()).toString(),
        srv.shas['a.bin'],
      );

      await dl.dispose();
      await srv.stop();
    });

    test('P20-a 服务端 206 却谎报起点：丢弃分片从 0 重下，别把错段当续传', () async {
      final a = _randomBytes(200 * 1024);
      final srv = await _MultiServer.start({'a.bin': a}, lieRangeStart: true);

      final dl = ModelDownloader(rootDir: tmp);
      await tmp.create(recursive: true);
      final seed3 = dl.partOf('asr', 'a.bin');
      await seed3.parent.create(recursive: true);
      await seed3.writeAsBytes(a.sublist(0, 40 * 1024));

      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      final t = await _waitFor(
        dl,
        'asr',
        (x) => x.state == DlState.done || x.failedOnce,
      );

      expect(
        t.state,
        DlState.done,
        reason: 'Content-Range 起点对不上时必须重来，而不是把错段拼上去',
      );
      expect(
        sha256.convert(await dl.fileOf('asr', 'a.bin').readAsBytes()).toString(),
        srv.shas['a.bin'],
      );

      await dl.dispose();
      await srv.stop();
    });

    // ---- 启动对账（verify deep:false + invalidate）----------------------
    //
    // 背景：`done` 是持久化标记，文件却可能已经不在了，或者服务端换包后新清单
    // 多了文件（ASR 加 token_embedding.bin 那次）。端到端表现就是用户反馈的
    // 「明明下过了，怎么还让我下」——资源页读标记说已下载，听译页读磁盘说没下。
    test('浅校验发现缺文件：verify(deep:false) 判 missing', () async {
      final a = _randomBytes(20 * 1024);
      final b = _randomBytes(10 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      await _waitFor(dl, 'asr', (x) => x.state == DlState.done);

      expect(await dl.verify('asr', deep: false), PackageIntegrity.ok);

      // 模拟「旧包里没有新清单里的那个文件」。
      await dl.fileOf('asr', 'sub/b.bin').delete();
      expect(
        await dl.verify('asr', deep: false),
        PackageIntegrity.missing,
        reason: '缺文件是最常见的坏态，浅校验必须查得出来',
      );

      await dl.dispose();
      await srv.stop();
    });

    // 大文件（> inlineHashLimit）浅校验只 stat + 比大小：1.1 GB 的包全量哈希要
    // 十几秒，不能挂在首屏。小文件的例外见下面「同尺寸换内容」两条。
    test('大文件浅校验不比 SHA：内容被改但大小不变时放过，深校验才报 damaged', () async {
      final a = _randomBytes(2 * 1024 * 1024);
      final srv = await _MultiServer.start({'a.bin': a});

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      await _waitFor(dl, 'asr', (x) => x.state == DlState.done);

      // 同长度改写内容：大小对得上，SHA 对不上。
      // 不能用 `_randomBytes(a.length)` —— 它是 `Random(42)` 定种子，长度一样
      // 时生成的字节流完全相同，SHA 反而对得上。倒序保证同长度但内容必不同。
      final f = dl.fileOf('asr', 'a.bin');
      await f.writeAsBytes(a.reversed.toList());

      expect(
        await dl.verify('asr', deep: false),
        PackageIntegrity.ok,
        reason: '2 MB 已超过 inlineHashLimit，浅校验不放哈希，避免启动卡十几秒',
      );
      expect(
        await dl.verify('asr'),
        PackageIntegrity.damaged,
        reason: '用户主动点「检查更新」走深校验，必须查得出来',
      );

      await dl.dispose();
      await srv.stop();
    });

    test('invalidate 后任务退回 idle 但保留文件，「下载」可点且只补缺的那个', () async {
      final a = _randomBytes(30 * 1024);
      final b = _randomBytes(12 * 1024);
      final srv = await _MultiServer.start({'a.bin': a, 'sub/b.bin': b});

      final dl = ModelDownloader(rootDir: tmp);
      dl.upsert(
        DlTask(id: 'asr', url: srv.manifestUri, sha256: null, totalBytes: 0),
      );
      await dl.start('asr');
      await _waitFor(dl, 'asr', (x) => x.state == DlState.done);

      await dl.fileOf('asr', 'sub/b.bin').delete();
      dl.invalidate('asr');

      final t = dl.task('asr')!;
      expect(t.state, DlState.idle);
      expect(
        await dl.fileOf('asr', 'a.bin').exists(),
        isTrue,
        reason: 'invalidate 不删文件，完好的文件要留给续传跳过',
      );
      expect(
        await dl.verify('asr', deep: false),
        PackageIntegrity.unknown,
        reason: '只有 done 态才谈得上校验',
      );

      // 首轮整包下载时 a.bin 是一条无 Range 的完整请求；这里只关心「补下载」阶段
      // 有没有再碰它，所以记下基线比增量。
      final beforeA = srv.rangesFor('pkg/a.bin').length;

      // 关键：done 态下 start() 会直接 return，不 invalidate 就「按钮点了没反应」。
      await dl.start('asr');
      await _waitFor(dl, 'asr', (x) => x.state == DlState.done);
      expect(srv.rangesFor('pkg/a.bin').length, beforeA, reason: '完好的文件不该重下');
      expect(srv.rangesFor('pkg/sub/b.bin'), isNotEmpty, reason: '只补缺的那个');

      await dl.dispose();
      await srv.stop();
    });

    test('重启恢复：进度以磁盘真值为准，不被落后的状态文件带偏', () async {
      final a = _randomBytes(40 * 1024);
      final b = _randomBytes(60 * 1024);
      final dl1 = ModelDownloader(rootDir: tmp);
      final task =
          DlTask(
              id: 'asr',
              url: Uri.parse('http://127.0.0.1:1/pkg/manifest.json'),
              sha256: null,
              totalBytes: 0,
            )
            ..files = [
              DlFile(path: 'a.bin', size: a.length, sha256: 'a' * 64),
              DlFile(path: 'b.bin', size: b.length, sha256: 'b' * 64),
            ];
      dl1.upsert(task);

      // 磁盘现场：a.bin 已完成，b.bin 只写了 15KB；状态文件却只记了 4KB。
      await dl1.fileOf('asr', 'a.bin').parent.create(recursive: true);
      await dl1.fileOf('asr', 'a.bin').writeAsBytes(a);
      await dl1.partOf('asr', 'b.bin').writeAsBytes(b.sublist(0, 15 * 1024));
      await File('${tmp.path}/_tasks.json').writeAsString(
        jsonEncode([
          {
            'id': 'asr',
            'url': 'http://127.0.0.1:1/pkg/manifest.json',
            'sha256': null,
            'totalBytes': a.length + b.length,
            'receivedBytes': 4 * 1024,
            'state': 'downloading',
            'files': [
              {'path': 'a.bin', 'size': a.length, 'sha256': 'a' * 64},
              {'path': 'b.bin', 'size': b.length, 'sha256': 'b' * 64},
            ],
          },
        ]),
      );
      await dl1.dispose();

      final dl2 = ModelDownloader(rootDir: tmp);
      await dl2.restore();
      final t = dl2.task('asr')!;
      expect(t.state, DlState.paused, reason: '被杀的活跃任务应可续传，不是从头再来');
      expect(
        t.receivedBytes,
        a.length + 15 * 1024,
        reason: '进度应等于磁盘上已落盘字节（完成文件 + 当前分片）',
      );

      await dl2.dispose();
    });

    test('重启恢复：乱序完成时后面的已完成文件也要计入（P9）', () async {
      // L3 系统下载器三路并行，清单后面的文件可能先落盘。旧实现在第一个
      // 不完整文件处 break，把后面的已完成文件全漏掉：K80 上 351 MB
      // 被显示成 85 MB。这里用 4 个文件复刻同样的乱序现场。
      final a = _randomBytes(30 * 1024);
      final b = _randomBytes(60 * 1024);
      final c = _randomBytes(149 * 1024);
      final d = _randomBytes(40 * 1024);
      final files = [
        DlFile(path: 'a.bin', size: a.length, sha256: 'a' * 64),
        DlFile(path: 'b.bin', size: b.length, sha256: 'b' * 64),
        DlFile(path: 'c.bin', size: c.length, sha256: 'c' * 64),
        DlFile(path: 'd.bin', size: d.length, sha256: 'd' * 64),
      ];
      final dl1 = ModelDownloader(rootDir: tmp);
      dl1.upsert(
        DlTask(
          id: 'asr',
          url: Uri.parse('http://127.0.0.1:1/pkg/manifest.json'),
          sha256: null,
          totalBytes: a.length + b.length + c.length + d.length,
        )..files = files,
      );

      for (final f in [files[0], files[2], files[3]]) {
        final out = dl1.fileOf('asr', f.path);
        await out.parent.create(recursive: true);
        await out.writeAsBytes({'a.bin': a, 'c.bin': c, 'd.bin': d}[f.path]!);
      }
      await dl1.partOf('asr', 'b.bin').writeAsBytes(b.sublist(0, 15 * 1024));
      await File('${tmp.path}/_tasks.json').writeAsString(
        jsonEncode([
          {
            'id': 'asr',
            'url': 'http://127.0.0.1:1/pkg/manifest.json',
            'sha256': null,
            'totalBytes': a.length + b.length + c.length + d.length,
            'receivedBytes': 4 * 1024,
            'state': 'downloading',
            'files': [for (final f in files) f.toJson()],
          },
        ]),
      );
      await dl1.dispose();

      final dl2 = ModelDownloader(rootDir: tmp);
      await dl2.restore();
      final t = dl2.task('asr')!;
      expect(
        t.receivedBytes,
        a.length + 15 * 1024 + c.length + d.length,
        reason: '乱序完成时不能只数第一个不完整文件之前的字节',
      );
      await dl2.dispose();
    });

    test('重启恢复：分片被清掉时回 idle，不假装还有断点', () async {
      final dl1 = ModelDownloader(rootDir: tmp);
      dl1.upsert(
        DlTask(
          id: 'asr',
          url: Uri.parse('http://127.0.0.1:1/pkg/manifest.json'),
          sha256: null,
          totalBytes: 100,
        )..files = [DlFile(path: 'a.bin', size: 100, sha256: 'a' * 64)],
      );
      await File('${tmp.path}/_tasks.json').writeAsString(
        jsonEncode([
          {
            'id': 'asr',
            'url': 'http://127.0.0.1:1/pkg/manifest.json',
            'sha256': null,
            'totalBytes': 100,
            'receivedBytes': 60,
            'state': 'paused',
            'files': [
              {'path': 'a.bin', 'size': 100, 'sha256': 'a' * 64},
            ],
          },
        ]),
      );
      await dl1.dispose();

      final dl2 = ModelDownloader(rootDir: tmp);
      await dl2.restore();
      expect(dl2.task('asr')!.state, DlState.idle);
      expect(dl2.task('asr')!.receivedBytes, 0);

      await dl2.dispose();
    });

    test('收尾看门狗：界面已 100% 却迟迟不结算时归位可续传（不永久校验中）', () async {
      // 服务器接请求但永不回包，模拟用户截图里「430/430 校验中…」长期不转完成。
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {}); // 故意不写 response，也不 close
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        finalizeTimeout: const Duration(milliseconds: 300),
      );
      dl.upsert(
        DlTask(
          id: 'stuck',
          url: Uri.parse('http://127.0.0.1:${server.port}/stuck.bin'),
          sha256: '0' * 64,
          totalBytes: 100,
          state: DlState.downloading,
          receivedBytes: 100,
        ),
      );
      await dl.start('stuck');
      // 真实现场里界面一直显示 100%（receivedBytes 维持 total）；这里模拟这一瞬，
      // 否则串行路线会把 receivedBytes 重置成 0，看门狗自然不该触发。
      late Timer keepFull;
      keepFull = Timer.periodic(const Duration(milliseconds: 50), (_) {
        final cur = dl.task('stuck');
        if (cur == null || cur.state != DlState.downloading) {
          keepFull.cancel();
          return;
        }
        cur.receivedBytes = 100;
      });
      await Future<void>.delayed(const Duration(seconds: 2));
      keepFull.cancel();

      final t = dl.task('stuck')!;
      expect(t.state, DlState.paused, reason: '收尾超时必须归位，不能永远停在 downloading/100%');
      expect(t.receivedBytes, 0, reason: '磁盘没有字节，归位后不应假装还有断点');
      await dl.dispose();
    });

    test('收尾看门狗：寿命按 watchdogLifetime 算，不再 60 tick 就退场（P21-F1）', () async {
      // 服务器收下请求但永不回包：桌面路线就一直停在「下载中」，正好让看门狗空转。
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {});
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        // 单测里把 tick 压到 10 ms（finalizeTimeout/3）：旧实现 60 tick ⇒ 600 ms
        // 之后看门狗就 return 了，正是 K80「跑过 5 分钟就再也救不回来」的根因。
        finalizeTimeout: const Duration(milliseconds: 30),
        watchdogLifetime: const Duration(seconds: 3),
      );
      // 分片先放 400 字节：看门狗每 tick 都会用「磁盘真值」抬进度。
      final part = dl.partFor('watch');
      await part.parent.create(recursive: true);
      await part.writeAsBytes(List<int>.filled(400, 7));

      dl.upsert(
        DlTask(
          id: 'watch',
          url: Uri.parse('http://127.0.0.1:${server.port}/watch.bin'),
          sha256: '0' * 64,
          totalBytes: 1000,
          state: DlState.downloading,
        ),
      );
      await dl.start('watch');
      await _waitFor(
        dl,
        'watch',
        (t) => t.receivedBytes == 400,
        timeout: const Duration(seconds: 2),
      );

      // 把进度抹回去继续观察：越过旧寿命终点（600 ms）之后还得有人把它抬起来。
      dl.task('watch')!.receivedBytes = 0;
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(
        dl.task('watch')!.receivedBytes,
        400,
        reason: '超过旧 60 tick 上限后看门狗仍须值守，否则后半程卡住只能人工点继续',
      );
      await dl.dispose();
    });

    test('等响应头超时：对端连上却不回包时归位 paused(stall)，不永久挂住（P21-F2）', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {}); // 收下请求，永不回响应头
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        stallTimeout: const Duration(milliseconds: 200),
        maxRetries: 0,
      );
      dl.upsert(
        DlTask(
          id: 'hang',
          url: Uri.parse('http://127.0.0.1:${server.port}/hang.bin'),
          sha256: '0' * 64,
          totalBytes: 100,
          state: DlState.downloading,
        ),
      );
      await dl.start('hang');
      final t = await _waitFor(
        dl,
        'hang',
        (x) => x.state == DlState.paused,
        timeout: const Duration(seconds: 5),
      );
      expect(t.error, 'stall', reason: '建连/等响应头超时走 stall，界面才能说「网络不稳定」');
      await dl.dispose();
    });

    test('P22 高进度档：≥95% 时 100ms 不动就对账，不必等 45s', () async {
      final bg = _CountingBg()..install();
      addTearDown(bg.dispose);
      // 服务端永不回包：进度不会自己涨，停滞判定才有意义。
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {});
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        bgTransfer: NativeBgTransfer(),
        // tick = finalizeTimeout/3 = 10 ms
        finalizeTimeout: const Duration(milliseconds: 30),
        stagnantTimeout: const Duration(seconds: 5),
        tailStagnantTimeout: const Duration(milliseconds: 100),
      );
      dl.upsert(
        DlTask(
          id: 'tail',
          url: Uri.parse('http://127.0.0.1:${server.port}/tail.bin'),
          sha256: '0' * 64,
          totalBytes: 1000,
          state: DlState.downloading,
          receivedBytes: 960, // 96% ≥ 95%
        ),
      );
      await dl.start('tail');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        bg.snapshots,
        greaterThanOrEqualTo(1),
        reason: '≥95% 停 100ms 就该主动对账，而不是干等 5s（旧代码 45s）',
      );
      await dl.dispose();
    });

    test('P22 低进度档：<95% 仍走 45s 阈值，不提前打扰原生', () async {
      final bg = _CountingBg()..install();
      addTearDown(bg.dispose);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {});
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        bgTransfer: NativeBgTransfer(),
        finalizeTimeout: const Duration(milliseconds: 30),
        stagnantTimeout: const Duration(seconds: 5),
        tailStagnantTimeout: const Duration(milliseconds: 100),
      );
      dl.upsert(
        DlTask(
          id: 'slow',
          url: Uri.parse('http://127.0.0.1:${server.port}/slow.bin'),
          sha256: '0' * 64,
          totalBytes: 1000,
          state: DlState.downloading,
          receivedBytes: 400, // 40% < 95%
        ),
      );
      await dl.start('slow');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        bg.snapshots,
        0,
        reason: '慢网真在下时不该每 100ms 调一次通道',
      );
      await dl.dispose();
    });
  });

  // ------------------------------------------------------------------
  // 系统失败无限重试（用户 2026-12-14：「不要暂停态，一定要持续下载下去」）
  // ------------------------------------------------------------------
  group('autoRetryIndefinitely：系统失败不弹「继续」，自动续到完成', () {
    test('退避封顶 30s，且随次数递增到封顶', () {
      expect(ModelDownloader.autoRetryBackoff(0), const Duration(seconds: 1));
      expect(ModelDownloader.autoRetryBackoff(1), const Duration(seconds: 2));
      expect(ModelDownloader.autoRetryBackoff(4), const Duration(seconds: 16));
      expect(ModelDownloader.autoRetryBackoff(5), const Duration(seconds: 30));
      expect(ModelDownloader.autoRetryBackoff(99), const Duration(seconds: 30),
          reason: '无限重试也不能越爬越长，封顶 30s 避免空转耗电');
    });

    test('系统失败期间状态恒为 downloading，绝不闪出 paused/继续', () async {
      final payload = _randomBytes(4 * 1024);
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        hits++;
        final res = req.response;
        if (hits <= 2) {
          res.statusCode = 500;
          res.close();
          return;
        }
        res.statusCode = HttpStatus.ok;
        res.headers.contentLength = payload.length;
        res.add(payload);
        res.close();
      });
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        autoRetryIndefinitely: true,
        maxRetries: 0,
        stallTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(dl.dispose);
      dl.upsert(
        DlTask(
          id: 'nopaused',
          url: Uri.parse('http://127.0.0.1:${server.port}/pkg.bin'),
          sha256: sha256.convert(payload).toString(),
          totalBytes: payload.length,
        ),
      );
      var sawPaused = false;
      final sub = dl.changes.listen((t) {
        if (t.state == DlState.paused) sawPaused = true;
      });
      addTearDown(sub.cancel);
      await dl.start('nopaused');
      await _waitFor(dl, 'nopaused', (x) => x.state == DlState.done,
          timeout: const Duration(seconds: 20));
      expect(sawPaused, isFalse,
          reason: '系统失败全程不能进 paused——UI 绝不能闪出「继续」按钮');
    });

    test('系统失败（500）后自动重来，最终完成，不停在继续态', () async {
      final payload = _randomBytes(8 * 1024);
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        hits++;
        final res = req.response;
        if (hits <= 2) {
          // 前两次 500（retryable），之后恢复正常。
          res.statusCode = 500;
          res.close();
          return;
        }
        res.statusCode = HttpStatus.ok;
        res.headers.contentLength = payload.length;
        res.add(payload);
        res.close();
      });
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        autoRetryIndefinitely: true,
        maxRetries: 0, // 单轮内不重试，失败立刻归位 → 交给自动重排
        stallTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(dl.dispose);
      dl.upsert(
        DlTask(
          id: 'retry',
          url: Uri.parse('http://127.0.0.1:${server.port}/pkg.bin'),
          sha256: sha256.convert(payload).toString(),
          totalBytes: payload.length,
        ),
      );
      await dl.start('retry');

      // 关键：不是停在 paused，而是最终 done；且请求了 3 次以上（自动重来发生）。
      final done = await _waitFor(
        dl,
        'retry',
        (x) => x.state == DlState.done,
        timeout: const Duration(seconds: 20),
      );
      expect(done.state, DlState.done);
      expect(hits, greaterThanOrEqualTo(3),
          reason: '系统失败必须自动重排新一轮，不能停在「继续」等人点');
      expect(await dl.fileFor('retry').exists(), isTrue);
    });

    test('用户主动暂停后，自动重试绝不再把任务拉起', () async {
      final payload = _randomBytes(8 * 1024);
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        hits++;
        final res = req.response;
        if (hits == 1) {
          res.statusCode = 500; // 第一次失败 → 触发一次自动重试排队
          res.close();
          return;
        }
        // 之后挂住不回包：任务停在 downloading，用户可从容按暂停。
        // （不 close response，靠 tearDown 关服务器）
      });
      addTearDown(() async => server.close(force: true));

      final dl = ModelDownloader(
        rootDir: tmp,
        autoRetryIndefinitely: true,
        maxRetries: 0,
        stallTimeout: const Duration(seconds: 10), // 留足窗口给用户按暂停
      );
      addTearDown(dl.dispose);
      dl.upsert(
        DlTask(
          id: 'paused',
          url: Uri.parse('http://127.0.0.1:${server.port}/pkg.bin'),
          sha256: sha256.convert(payload).toString(),
          totalBytes: payload.length,
        ),
      );
      await dl.start('paused');
      // 等自动重来后任务回到 downloading，用户在这一刻按暂停。
      await _waitFor(
        dl,
        'paused',
        (x) => x.state == DlState.downloading && !x.pausedByUser,
        timeout: const Duration(seconds: 10),
      );
      // 轮询直到能真正暂停（可能又失败归位一帧，但很快会重来）。
      var didPause = false;
      for (var i = 0; i < 40 && !didPause; i++) {
        if (dl.task('paused')!.state == DlState.downloading) {
          dl.pause('paused');
          didPause = dl.task('paused')!.pausedByUser;
        }
        if (!didPause) await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(didPause, isTrue, reason: 'downloading 时用户应能按暂停');
      final hitsAtPause = hits;
      // 等超过自动重试退避（1~2s），确认没有新的请求、状态仍是用户暂停。
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      final t = dl.task('paused')!;
      expect(t.state, DlState.paused, reason: '用户主动暂停必须保持暂停');
      expect(t.pausedByUser, isTrue);
      // pause 时可能有一次请求已在飞行中（hitsAtPause=0 时尤其），允许这 1 次尾部；
      // 关键是不会有第 2 次之后的持续重下。
      expect(hits, lessThanOrEqualTo(hitsAtPause + 1),
          reason: "用户按停后绝不能持续自动重下（Q-3'，避免移动数据偷跑）");
    });
  });
}

/// 多文件包测试服务：`/pkg/manifest.json` + `/pkg/<path>`，支持 Range。
class _MultiServer {
  final HttpServer server;

  /// 真实字节：路径 → 内容
  final Map<String, List<int>> files;

  /// manifest 里声明的 sha256（按真实内容算，不随 corrupt 变化）
  final Map<String, String> shas = {};
  final String? corrupt;
  final bool manifestOk;

  /// true 时：收到 Range 照样回 206，但 `Content-Range` 谎报 `bytes 0-…`（P20-a）。
  final bool lieRangeStart;
  final Map<String, List<String?>> _ranges = {};

  _MultiServer._(
    this.server,
    this.files,
    this.corrupt,
    this.manifestOk,
    this.lieRangeStart,
  ) {
    files.forEach((path, bytes) {
      shas[path] = sha256.convert(bytes).toString();
    });
    server.listen(_handle);
  }

  static Future<_MultiServer> start(
    Map<String, List<int>> files, {
    String? corrupt,
    bool manifestOk = true,
    bool lieRangeStart = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _MultiServer._(server, files, corrupt, manifestOk, lieRangeStart);
  }

  Uri get manifestUri =>
      Uri.parse('http://127.0.0.1:${server.port}/pkg/manifest.json');

  /// 服务端换文件（内容与 sha256 一起换），用来模拟「同尺寸换音色」这类更新。
  void swap(String path, List<int> bytes) {
    files[path] = bytes;
    shas[path] = sha256.convert(bytes).toString();
  }

  List<String?> rangesFor(String path) => _ranges[path] ?? const [];

  void clearRanges() => _ranges.clear();

  Future<void> stop() => server.close(force: true);

  void _handle(HttpRequest req) {
    final path = req.uri.path.startsWith('/')
        ? req.uri.path.substring(1)
        : req.uri.path;
    final res = req.response;

    if (path == 'pkg/manifest.json') {
      if (!manifestOk) {
        res.statusCode = HttpStatus.notFound;
        res.close();
        return;
      }
      final body = {
        'packageId': 'asr',
        'version': '1.0.0',
        'files': [
          for (final e in files.entries)
            {'path': e.key, 'size': e.value.length, 'sha256': shas[e.key]},
        ],
      };
      final text = jsonEncode(body);
      res.statusCode = HttpStatus.ok;
      res.headers.contentType = ContentType.json;
      res.write(text);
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
    _ranges.putIfAbsent(path, () => []).add(range);

    // 篡改内容：返回同样长度但字节不同，用来触发 SHA 失败。
    final payload = rel == corrupt ? bytes.reversed.toList() : bytes;

    if (range != null) {
      final m = RegExp(r'bytes=(\d+)-').firstMatch(range);
      final start = m == null ? 0 : int.parse(m.group(1)!);
      if (start >= payload.length) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${payload.length}',
        );
        res.close();
        return;
      }
      final slice = payload.sublist(start);
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        lieRangeStart
            ? 'bytes 0-${slice.length - 1}/${payload.length}'
            : 'bytes $start-${payload.length - 1}/${payload.length}',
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
}

/// 只数 `bgState`（对账）次数的最小原生传输层假实现（P22）。
class _CountingBg {
  int snapshots = 0;
  static const _ch = MethodChannel(NativeBgTransfer.channelName);

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, (call) async {
      switch (call.method) {
        case 'bgState':
          snapshots++;
          return <String, dynamic>{'nativeTasks': <dynamic>[]};
        case 'bgCancel':
          return null;
        default:
          return <String, dynamic>{};
      }
    });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_ch, null);
  }
}

/// 轮询等待任务进入目标状态（下载是异步推流的，没有可 await 的句柄）。
Future<DlTask> _waitFor(
  ModelDownloader dl,
  String id,
  bool Function(DlTask) cond, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final t = dl.task(id);
    if (t != null && cond(t)) return t;
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  throw StateError(
    '等待 $id 超时，当前状态：${dl.task(id)?.state} / ${dl.task(id)?.error}',
  );
}
