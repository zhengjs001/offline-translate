import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/download_foreground.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';

import 'support/system_channel_stub.dart';

/// 记录用的假输出端：只关心「什么时候推、推了什么内容」。
class _RecordingSink implements DownloadNoticeSink {
  final List<({String text, int done, int total})> syncs = [];
  int stops = 0;

  @override
  Future<void> sync({required String text, int done = -1, int total = -1}) async {
    syncs.add((text: text, done: done, total: total));
  }

  @override
  Future<void> stop() async => stops++;
}

/// 最简 HTTP 服务：单文件直链包，可分块限速。
///
/// 限速是给「两个任务并发」那条用例用的：本地回环 300KB 几毫秒就传完，
/// 第二个任务 start 时第一个早就 done 了，永远观察不到聚合态。
class _Srv {
  final HttpServer server;
  final List<int> body;
  final String sha;
  final Duration chunkDelay;
  final int chunkSize;

  _Srv._(this.server, this.body, this.chunkDelay, this.chunkSize)
      : sha = sha256.convert(body).toString();

  static Future<_Srv> start(
    List<int> body, {
    Duration chunkDelay = Duration.zero,
    int chunkSize = 32 * 1024,
  }) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final t = _Srv._(s, body, chunkDelay, chunkSize);
    s.listen((req) async {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = body.length;
      for (var i = 0; i < body.length; i += chunkSize) {
        final end = min(i + chunkSize, body.length);
        req.response.add(body.sublist(i, end));
        await req.response.flush();
        if (chunkDelay > Duration.zero) {
          await Future<void>.delayed(chunkDelay);
        }
      }
      await req.response.close();
    });
    return t;
  }

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/pkg.bin');
  Future<void> stop() => server.close(force: true);
}

List<int> _bytes(int n) {
  final r = Random(7);
  return List<int>.generate(n, (_) => r.nextInt(256));
}

void main() {
  // 通道契约用例需要 binding 提供的 mock messenger。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('前台服务通知：ModelDownloader 何时推 / 何时收', () {
    late Directory tmp;
    late _RecordingSink sink;
    late _Srv srv;
    late ModelDownloader dl;
    final payload = _bytes(300 * 1024);

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('fg_test_');
      sink = _RecordingSink();
      srv = await _Srv.start(payload);
      dl = ModelDownloader(
        rootDir: tmp,
        noticeSink: sink,
        // 关掉节流：默认 700ms 会把连续的进度事件全吞掉，测不出「每一步都推」。
        noticeThrottle: Duration.zero,
      );
    });

    tearDown(() async {
      await dl.dispose();
      await srv.stop();
      if (await tmp.exists()) {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('开始下载立刻拉起服务，不必等到第一个 chunk', () async {
      dl.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));

      await dl.start('asr.qwen3-asr-0.6b');

      expect(sink.syncs, isNotEmpty, reason: '一进 downloading 就要有前台服务，否则切后台立刻被冻结');
      expect(sink.syncs.first.total, payload.length, reason: '总量要给到，通知才能画进度条');
      expect(sink.syncs.first.done, 0);
      expect(sink.stops, 0);
    });

    test('下载完成后收掉服务与通知', () async {
      dl.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));

      await dl.start('asr.qwen3-asr-0.6b');
      await dl.changes
          .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
          .timeout(const Duration(seconds: 15));

      expect(sink.stops, greaterThan(0), reason: '没有 downloading 任务时必须停服务，否则留一条假通知');
      // 完成后不应再有新进度推送把通知顶回来。
      final n = sink.syncs.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sink.syncs.length, n);
    });

    test('暂停即收服务（数据已落盘，不需要保活）', () async {
      dl.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));
      await dl.start('asr.qwen3-asr-0.6b');
      final before = sink.stops;

      dl.pause('asr.qwen3-asr-0.6b');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(sink.stops, greaterThan(before), reason: '暂停态不应挂「已暂停」通知');
    });

    test('取消下载后收服务', () async {
      dl.upsert(DlTask(
        id: 'tts.melo-zh-en',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));
      await dl.start('tts.melo-zh-en');
      final before = sink.stops;

      dl.cancel('tts.melo-zh-en');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(sink.stops, greaterThan(before));
    });

    test('未注入 noticeBuilder 时用默认文案，且进度单调递增', () async {
      dl.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));
      await dl.start('asr.qwen3-asr-0.6b');
      await dl.changes
          .firstWhere((t) => t.state == DlState.done || t.state == DlState.failed)
          .timeout(const Duration(seconds: 15));

      expect(sink.syncs.first.text, '正在下载资源包');
      final dones = sink.syncs.map((e) => e.done).toList();
      for (var i = 1; i < dones.length; i++) {
        expect(dones[i], greaterThanOrEqualTo(dones[i - 1]), reason: '通知里的已完成字节不能倒退');
      }
      expect(dones.last, payload.length);
    });

    test('注入 noticeBuilder 后文案可本地化（跟随 App 语言）', () async {
      dl.noticeBuilder = (ids, done, total) => 'Downloading ${ids.length}';
      dl.upsert(DlTask(
        id: 'mt.qwen3-0.6b',
        url: srv.uri,
        sha256: srv.sha,
        totalBytes: payload.length,
      ));
      await dl.start('mt.qwen3-0.6b');

      expect(sink.syncs.first.text, 'Downloading 1');
    });

    test('两个任务并发时聚合总量，而不是各推各的', () async {
      // 换成限速服务器：不限速的话第一个任务在下第二个 start 之前就 done 了，
      // 根本不存在「两个同时在下」的窗口，这条用例会随机器快慢随机失败。
      final slow = await _Srv.start(
        payload,
        chunkDelay: const Duration(milliseconds: 40),
        chunkSize: 20 * 1024,
      );
      // 独立的落盘目录：两个 downloader 共用一个 rootDir 会抢写同一个 _tasks.json。
      final tmp2 = await Directory.systemTemp.createTemp('fg_test2_');
      final dl2 = ModelDownloader(
        rootDir: tmp2,
        noticeSink: sink,
        noticeThrottle: Duration.zero,
      );
      addTearDown(() async {
        await dl2.dispose();
        await slow.stop();
        if (await tmp2.exists()) {
          try {
            await tmp2.delete(recursive: true);
          } catch (_) {}
        }
      });

      dl2.upsert(DlTask(
        id: 'asr.qwen3-asr-0.6b',
        url: slow.uri,
        sha256: slow.sha,
        totalBytes: payload.length,
      ));
      dl2.upsert(DlTask(
        id: 'tts.melo-zh-en',
        url: slow.uri,
        sha256: slow.sha,
        totalBytes: payload.length,
      ));
      await dl2.start('asr.qwen3-asr-0.6b');
      await dl2.start('tts.melo-zh-en');

      expect(
        sink.syncs.any((e) => e.total == payload.length * 2),
        isTrue,
        reason: '通知只有一条，总量必须是所有活跃任务之和，不能按单个任务各推各的',
      );
    });
  });

  group('DownloadForeground 通道契约与节流', () {
    late List<String> calls;

    setUp(() {
      DownloadForeground.debugReset();
      DownloadForeground.debugForceSupported = true;
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('kunjingai/bg'), (call) async {
        calls.add(call.method);
        return call.method == 'start' ? true : null;
      });
    });

    tearDown(() {
      DownloadForeground.debugReset();
      installBgChannelStub(); // 恢复全包默认桩，别把后续用例的通道打没了
    });

    test('首次 sync 走 start，之后走 update', () async {
      await DownloadForeground.sync(text: 'A', done: 1, total: 100);
      await DownloadForeground.sync(text: 'A', done: 50, total: 100);

      expect(calls, ['start', 'update']);
    });

    test('节流窗口内文案与百分比都没变时只推一次', () async {
      await DownloadForeground.sync(text: 'A', done: 100, total: 1000); // 10%
      await DownloadForeground.sync(text: 'A', done: 104, total: 1000); // 仍是 10%

      expect(calls, ['start'], reason: '每 chunk 都跨进程 IPC 会拖慢下载');
    });

    test('百分比跨档立即推，不等节流窗口', () async {
      await DownloadForeground.sync(text: 'A', done: 100, total: 1000); // 10%
      await DownloadForeground.sync(text: 'A', done: 200, total: 1000); // 20%

      expect(calls, ['start', 'update']);
    });

    test('文案变化立即推', () async {
      await DownloadForeground.sync(text: 'A', done: 100, total: 1000);
      await DownloadForeground.sync(text: 'B', done: 100, total: 1000);

      expect(calls, ['start', 'update']);
    });

    test('stop 后归零，下次 sync 重新走 start', () async {
      await DownloadForeground.sync(text: 'A', done: 1, total: 100);
      await DownloadForeground.stop();
      await DownloadForeground.sync(text: 'A', done: 1, total: 100);

      expect(calls, ['start', 'stop', 'start']);
    });

    test('未运行时 stop 不打扰原生', () async {
      await DownloadForeground.stop();
      expect(calls, isEmpty);
    });

    test('finish 走 finish 而不是 stop（完成态要留在通知栏）', () async {
      await DownloadForeground.sync(text: 'A', done: 1, total: 100);
      await DownloadForeground.finish('资源已下载完成');

      expect(calls, ['start', 'finish'],
          reason: 'App 内不做下载指示，通知栏是唯一凭据，不能被撤掉');
    });

    test('finish 之后状态归零，下一轮重新走 start', () async {
      await DownloadForeground.sync(text: 'A', done: 1, total: 100);
      await DownloadForeground.finish('资源已下载完成');
      await DownloadForeground.sync(text: 'B', done: 1, total: 100);

      expect(calls, ['start', 'finish', 'start']);
    });

    test('服务没起来也能发完成通知（极短下载）', () async {
      await DownloadForeground.finish('资源已下载完成');

      expect(calls, ['finish'], reason: '不能因为没跑前台服务就吞掉完成提示');
    });
  });

  group('bg 通道参数契约（与安卓 call.argument 逐字一致）', () {
    late List<MethodCall> msgs;

    setUp(() {
      DownloadForeground.debugReset();
      DownloadForeground.debugForceSupported = true;
      msgs = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('kunjingai/bg'), (call) async {
        msgs.add(call);
        return call.method == 'start' ? true : null;
      });
    });

    tearDown(() {
      DownloadForeground.debugReset();
      installBgChannelStub();
    });

    // 键名是**跨语言契约**：安卓 `call.argument<String>("text")`、iOS
    // `args["text"] as? String`，Dart 侧改一个键名，两个原生实现会同时静默读不到
    // —— 表现是通知永远显示默认文案、进度永远 -1，不报错。
    test('start / update 都带 text / done / total 三个键', () async {
      await DownloadForeground.sync(text: '正在下载语音识别模型', done: 0, total: 100);
      await DownloadForeground.sync(text: '正在下载语音识别模型', done: 60, total: 100);

      final a1 = msgs[0].arguments as Map;
      expect(a1.keys.toSet(), {'text', 'done', 'total'});
      expect(a1['text'], '正在下载语音识别模型');
      expect(a1['done'], 0);
      expect(a1['total'], 100);

      final a2 = msgs[1].arguments as Map;
      expect(a2['done'], 60, reason: '进度必须逐次推上去，不能一直是 0');
    });

    test('finish 只带 text（两端都只读这一个键）', () async {
      await DownloadForeground.sync(text: 'A', done: 0, total: 10);
      await DownloadForeground.finish('资源已下载完成');

      final last = msgs.last;
      expect(last.method, 'finish');
      expect((last.arguments as Map).keys.toSet(), {'text'});
      expect((last.arguments as Map)['text'], '资源已下载完成');
    });
  });
}
