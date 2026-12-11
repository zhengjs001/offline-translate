import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/native_bg_transfer.dart';

/// M2b-2：iOS 后台传输接入 Dart 下载引擎的契约测试。
///
/// 这些用例**不碰真机**：把 `kunjingai/bg` 与 `kunjingai/bg/events` 两条通道用
/// mock handler 假装成原生，再断言「我们发过去的东西对不对、回来的事件能不能
/// 被接住」。真机行为（系统守护进程、被杀重启）只能上机验，这里管的是两端
/// 参数与顺序 —— 而这正是最容易悄悄错的地方（字段名、id 约定、先预约后投递）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const callChannel = MethodChannel(NativeBgTransfer.channelName);
  const eventChannel = MethodChannel(NativeBgTransfer.eventsName);

  late Directory tmp;

  /// 假原生：记录收到的调用，按 [content] 把字节直接写到 `dest`。
  late List<MethodCall> calls;
  late Map<String, List<int>> content;
  /// 置 true 时只排队、绝不回事件（模拟「切后台后 Dart 收不到任何事件」）。
  late bool mute;

  void pushEvent(Map<String, Object?> payload) {
    // 必须走 `handlePlatformMessage` 而不是 `channelBuffers.push`：
    // 后者是「平台侧把消息塞进缓冲区，等引擎来取」，单测里没有引擎，
    // 消息会被安静地丢掉（表现为「原生明明发了事件，Dart 永远等不到」）。
    final data = const StandardMethodCodec()
        .encodeMethodCall(MethodCall('file', payload));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(eventChannel.name, data, (ByteData? _) {});
  }

  void answer(String id, List<int> data, String dest) {
    Timer.run(() async {
      final f = File(dest);
      await f.parent.create(recursive: true);
      await f.writeAsBytes(data);
      pushEvent({
        'id': id,
        'done': data.length,
        'total': data.length,
        'state': 'done',
        'error': '',
      });
    });
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('bgtransfer');
    calls = [];
    content = {};
    mute = false;

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(callChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'bgEnqueue':
          final files = ((call.arguments as Map)['files'] as List)
              .cast<Map<dynamic, dynamic>>();
          var queued = 0;
          for (final f in files) {
            final id = f['id'] as String;
            final dest = f['dest'] as String;
            final data = content[dest];
            if (data == null) continue; // 假装「目标已存在，跳过」
            queued++;
            if (!mute) answer(id, data, dest);
          }
          return {'queued': queued, 'skipped': files.length - queued, 'active': queued};
        case 'bgCancel':
          return null;
        case 'bgState':
          return {'running': false, 'remaining': 0.0, 'nativeTasks': const []};
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callChannel, null);
    await tmp.delete(recursive: true);
  });

  DlFile mkFile(String path, List<int> bytes) => DlFile(
        path: path,
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
      );

  /// 本文件测的就是原生后台会话那条路。
  ///
  /// A+ 之后**不再按前后台分流**：只要注入了 `bgTransfer` 就整批交给系统会话，
  /// 所以这里也不需要（也没有）`isForeground` 可传。
  ModelDownloader mkDl({
    int retries = 2,
    NativeBgTransfer? bg,
    Duration? stall,
  }) =>
      ModelDownloader(
        rootDir: tmp,
        bgTransfer: bg ?? NativeBgTransfer(),
        maxRetries: retries,
        stallTimeout: stall ?? const Duration(seconds: 30),
        noticeThrottle: Duration.zero,
      );

  test('多文件包走原生：id 用 <包id>|<路径>，下完仍由 Dart 校验并判 done', () async {
    final a = List<int>.generate(4096, (i) => i % 251);
    final b = List<int>.generate(2048, (i) => (i * 7) % 253);
    final dl = mkDl();
    final ta = mkFile('a.bin', a);
    final tb = mkFile('sub/b.bin', b);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length + b.length,
      files: [ta, tb],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;
    content[dl.fileOf('pkg', 'sub/b.bin').path] = b;

    await dl.start('pkg');
    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.done || x.state == DlState.failed);

    expect(t.state, DlState.done, reason: '两个文件都校验通过');
    expect(await dl.fileOf('pkg', 'sub/b.bin').length(), b.length);

    final enq = calls.where((c) => c.method == 'bgEnqueue').toList();
    // A+：**一次投递，两个文件一起排队**。
    // 旧实现是一个文件一次 enqueue，投下一个要等 Dart 醒过来 —— 用户在中间
    // 锁屏，Dart 冻住，第二个文件永远投不出去，这就是「锁屏后进度不动」。
    expect(enq.length, 1, reason: '整批一次投递，不依赖 Dart 是否还活着');
    final files = ((enq.first.arguments as Map)['files'] as List).cast<Map>();
    expect(files.length, 2, reason: '两个待下文件要在同一次 enqueue 里');
    final first = files.first;
    expect(first['id'], 'pkg|a.bin', reason: 'id 必须是「包id|相对路径」');
    expect(first['dest'], dl.fileOf('pkg', 'a.bin').path);
    expect(first['url'], 'https://example.test/pkg/a.bin',
        reason: 'URL 相对 manifest 解析，与 HttpClient 路线一致');
    final second = files.last;
    expect(second['id'], 'pkg|sub/b.bin', reason: '包内子目录也要能区分');

    await dl.dispose();
  });

  test('原生下完但 SHA 不符：删掉重下，重试用尽后 failed/error=sha', () async {
    final good = List<int>.generate(1024, (i) => i % 97);
    final bad = List<int>.generate(1024, (i) => (i + 1) % 97); // 同尺寸、异内容
    final dl = mkDl(retries: 0);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: good.length,
      files: [mkFile('a.bin', good)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = bad;

    await dl.start('pkg');
    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.done || x.state == DlState.failed);

    expect(t.state, DlState.failed);
    expect(t.error, 'sha', reason: '校验权在 Dart，原生的 done 不作数');
    expect(await dl.fileOf('pkg', 'a.bin').exists(), isFalse,
        reason: '坏文件必须删掉，否则下次「存在即跳过」永远修不好');

    await dl.dispose();
  });

  test('原生一直没事件时，暂停能打断它并只取消这一个文件', () async {
    mute = true;
    final dl = mkDl();
    final a = List<int>.generate(1024, (i) => i % 89);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a), mkFile('b.bin', a)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;

    await dl.start('pkg');
    // 等它真投出去（投递是异步的），再暂停。
    await _until(() => calls.any((c) => c.method == 'bgEnqueue'));
    dl.pause('pkg');

    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.paused);
    expect(t.state, DlState.paused);
    expect(t.interrupted, isFalse, reason: '用户自己按的暂停，不是「上次中断」');
    expect(t.receivedBytes, 0, reason: '原生分片随临时文件丢弃，进度回到底数');

    await _until(() => calls.any((c) => c.method == 'bgCancel'));
    final cancel = calls.lastWhere((c) => c.method == 'bgCancel');
    final ids = ((cancel.arguments as Map)['ids'] as List).cast<String>();
    expect(ids, contains('pkg|a.bin'));

    await dl.dispose();
  });

  test('cancel 清掉 interrupted，避免文案一直挂着「上次中断」', () async {
    final dl = mkDl();
    final a = List<int>.generate(512, (i) => i % 31);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;
    await dl.restore();

    // 手工造一个「被杀时正在下」的持久化任务。
    final t = dl.task('pkg')!;
    t.state = DlState.downloading;
    t.receivedBytes = a.length;

    var seen = <DlTask>[];
    final sub = dl.changes.listen(seen.add);
    dl.cancel('pkg');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(seen.last.state, DlState.idle);
    expect(seen.last.interrupted, isFalse);
    expect(dl.task('pkg')!.receivedBytes, 0);

    await dl.dispose();
  });

  test('restore：被杀时正在下的任务恢复成 paused + interrupted（安卓同款）', () async {
    final a = List<int>.generate(4096, (i) => i % 7);
    final b = List<int>.generate(8192, (i) => i % 11);
    // 磁盘：a 已完整、b 下了 512 字节的分片。
    final dl = ModelDownloader(rootDir: tmp, noticeThrottle: Duration.zero);
    await dl.dirFor('pkg').create(recursive: true);
    await dl.fileOf('pkg', 'a.bin').writeAsBytes(a);
    await dl.partOf('pkg', 'b.bin').writeAsBytes(b.sublist(0, 512));
    // 状态文件：被杀那一刻写着 downloading，字节数落后于磁盘。
    await File('${tmp.path}/_tasks.json').writeAsString(jsonEncode([
      DlTask(
        id: 'pkg',
        url: Uri.parse('https://example.test/pkg/manifest.json'),
        sha256: null,
        totalBytes: a.length + b.length,
        state: DlState.downloading,
        receivedBytes: 1024,
        files: [mkFile('a.bin', a), mkFile('b.bin', b)],
      ).toJson(),
    ]));

    await dl.restore();
    final t = dl.task('pkg')!;
    expect(t.state, DlState.paused, reason: '要能续传，不能假装还在下');
    expect(t.interrupted, isTrue, reason: '这是「上次中断」，UI 得催用户点继续');
    expect(t.receivedBytes, a.length + 512, reason: '进度按磁盘真值校正');

    await dl.dispose();
  });

  test('restore（有原生传输）：不按磁盘校正，保住「已下 62%」', () async {
    final a = List<int>.generate(4096, (i) => i % 7);
    final b = List<int>.generate(8192, (i) => i % 11);
    final total = a.length + b.length;
    final withBg = 62 * total ~/ 100;
    // iOS：字节在系统侧的临时文件里，磁盘上只有一个空目录。
    final dl = ModelDownloader(
      rootDir: tmp,
      bgTransfer: NativeBgTransfer(),
      noticeThrottle: Duration.zero,
    );
    await dl.dirFor('pkg').create(recursive: true);
    await File('${tmp.path}/_tasks.json').writeAsString(jsonEncode([
      DlTask(
        id: 'pkg',
        url: Uri.parse('https://example.test/pkg/manifest.json'),
        sha256: null,
        totalBytes: total,
        state: DlState.downloading,
        receivedBytes: withBg,
        files: [mkFile('a.bin', a), mkFile('b.bin', b)],
      ).toJson(),
    ]));

    await dl.restore();
    final t = dl.task('pkg')!;
    expect(t.state, DlState.paused);
    expect(t.interrupted, isTrue);
    expect(t.receivedBytes, withBg,
        reason: '磁盘校正会把 62% 抹成 0；真实进度应由 bgState 对账补');

    await dl.dispose();
  });

  test('DlTask.interrupted 会落盘并读回（强杀后才认得出「上次中断」）', () {
    final t = DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: 100,
      state: DlState.paused,
      receivedBytes: 62,
      interrupted: true,
    );
    final back = DlTask.fromJson(
      jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>,
    );
    expect(back.interrupted, isTrue);
    expect(back.receivedBytes, 62);
    // 干净的任务不写这个键，避免老版本状态文件被无谓地改写。
    final clean = DlTask(
      id: 'pkg2',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: 1,
    );
    expect(clean.toJson().containsKey('interrupted'), isFalse);
    expect(DlTask.fromJson(clean.toJson()).interrupted, isFalse);
  });

  test('批量并行时进度按「已完成 + 各在跑」聚合，事件交错也不会跳回 0', () async {
    // A+ 的核心风险点：串行版 `receivedBytes = baseBytes + e.done` 里只有一个
    // 文件在跑，怎么写都对；批量后多个文件同时收字节，那个公式会让后到的
    // 事件把别人的进度覆盖掉，肉眼看到的就是「进度条一会儿涨一会儿退」。
    mute = true; // 先只排队，事件我们自己按需推
    final a = List<int>.generate(4096, (i) => i % 251);
    final b = List<int>.generate(2048, (i) => (i * 7) % 253);
    final dl = mkDl();
    final ta = mkFile('a.bin', a);
    final tb = mkFile('sub/b.bin', b);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length + b.length,
      files: [ta, tb],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;
    content[dl.fileOf('pkg', 'sub/b.bin').path] = b;

    await dl.start('pkg');
    await _until(() => calls.any((c) => c.method == 'bgEnqueue'));

    pushEvent({
      'id': 'pkg|a.bin', 'done': 2048, 'total': a.length,
      'state': 'running', 'error': '',
    });
    pushEvent({
      'id': 'pkg|sub/b.bin', 'done': 1024, 'total': b.length,
      'state': 'running', 'error': '',
    });
    pushEvent({
      'id': 'pkg|a.bin', 'done': 4096, 'total': a.length,
      'state': 'running', 'error': '',
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(dl.task('pkg')!.receivedBytes, 4096 + 1024,
        reason: '两个在跑文件的字节要相加；交集覆盖的话这里只有 4096 或 1024');

    // 收尾：文件落盘后推 done，两个 waiter 都应在阶段 2 就预约好、这里直接命中。
    await dl.fileOf('pkg', 'a.bin').writeAsBytes(a);
    await dl.fileOf('pkg', 'sub/b.bin').writeAsBytes(b);
    pushEvent({
      'id': 'pkg|a.bin', 'done': a.length, 'total': a.length,
      'state': 'done', 'error': '',
    });
    pushEvent({
      'id': 'pkg|sub/b.bin', 'done': b.length, 'total': b.length,
      'state': 'done', 'error': '',
    });

    final t = await _waitFor(dl, 'pkg',
        (x) => x.state == DlState.done || x.state == DlState.failed);
    expect(t.state, DlState.done);
    expect(t.receivedBytes, a.length + b.length, reason: '完成后要顶到总量');
    await dl.dispose();
  });

  test('原生停滞：看门狗取消重投，用尽重试后 failed/bg_stall 而不是永远等', () async {
    // 这是「98% 停一整晚」的直接回归钉子。旧代码在这里 `continue`，系统既不
    // 回调也不报错时没有任何出口。
    mute = true;
    final a = List<int>.generate(4096, (i) => i % 97);
    final dl = mkDl(retries: 1, stall: const Duration(milliseconds: 120));
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;

    await dl.start('pkg');
    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.failed);

    expect(t.state, DlState.failed);
    expect(t.error, 'bg_stall', reason: '要能区分「停滞」和「校验失败/网络失败」');

    final enq = calls.where((c) => c.method == 'bgEnqueue').length;
    expect(enq, 2, reason: 'maxRetries=1 → 首次 + 一次重投，不能无限重投');
    final cancels = calls.where((c) => c.method == 'bgCancel').length;
    expect(cancels, greaterThanOrEqualTo(2),
        reason: '每次停滞都要先取消系统里那个挂住的任务，否则会叠出僵尸任务');

    await dl.dispose();
  });
}

Future<DlTask> _waitFor(
  ModelDownloader dl,
  String id,
  bool Function(DlTask) ready,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    final t = dl.task(id);
    if (t != null && ready(t)) return t;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('等不到条件成立：${dl.task(id)?.state} ${dl.task(id)?.error}');
}

Future<void> _until(bool Function() cond) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('条件一直不成立');
}
