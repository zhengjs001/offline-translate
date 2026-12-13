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

  /// 暂停保留的前缀字节表（nid → 字节）。默认空；可注入以复现「DM 报数虚高、
  /// 实际拷进 .keep 更少」的进度倒退场景。
  late Map<String, int> keptOffsets;

  /// `bgState` 返回的原生任务快照。默认空；P18 用例注入「系统侧已完成」的
  /// 条目，验证进度停滞时的主动对账能把卡住的进度救回来。
  late List<Map<String, Object?>> nativeTasks;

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
    keptOffsets = {};
    nativeTasks = [];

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
        // 暂停走这条：原生回「每个文件保住了多少字节」。
        case 'bgPause':
          return <String, Object>{};
        // 续传基线：还留着前缀的 nid → 字节数。
        case 'bgOffsets':
          return keptOffsets;
        case 'bgState':
          return {
            'running': false,
            'remaining': 0.0,
            'nativeTasks': nativeTasks,
          };
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(callChannel, null);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {
      // 停不住的协程可能在 dispose 之后又建了空目录/写了分片，Windows 上
      // 表现成 errno 145「目录不是空的」。临时目录删不掉不影响任何断言，
      // 别让它把用例判红（曾让"停滞只记账"这条偶发失败）。
    }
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
    Duration? bgStall,
    Duration? finalize,
    Duration? stagnant,
  }) =>
      ModelDownloader(
        rootDir: tmp,
        bgTransfer: bg ?? NativeBgTransfer(),
        maxRetries: retries,
        stallTimeout: stall ?? const Duration(seconds: 30),
        bgStallTimeout: bgStall ?? const Duration(minutes: 5),
        finalizeTimeout: finalize ?? const Duration(seconds: 180),
        stagnantTimeout: stagnant ?? const Duration(seconds: 45),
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
    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.done || x.failedOnce);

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
    final t = await _waitFor(dl, 'pkg', (x) => x.state == DlState.done || x.failedOnce);

    expect(t.state, DlState.paused);
    expect(t.failedOnce, isTrue);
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

    // **暂停必须是 bgPause，不能是 bgCancel**（2026-12-12 真机回归）：
    // `bgCancel` 会 `manager.remove` 并把临时文件删掉，K80 实测暂停后 73 MB
    // 白下、界面从 11% 掉回 0%。`bgPause` 先把前缀拷成 `.keep` 再停任务，
    // 续传才有得续。
    await _until(() => calls.any((c) => c.method == 'bgPause'));
    final pauseCall = calls.lastWhere((c) => c.method == 'bgPause');
    final ids = ((pauseCall.arguments as Map)['ids'] as List).cast<String>();
    expect(ids, contains('pkg|a.bin'));
    expect(
      calls.where((c) => c.method == 'bgCancel'),
      isEmpty,
      reason: '暂停绝不能走 cancel —— 那是「删掉已下字节」的语义',
    );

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
        (x) => x.state == DlState.done || x.failedOnce);
    expect(t.state, DlState.done);
    expect(t.receivedBytes, a.length + b.length, reason: '完成后要顶到总量');
    await dl.dispose();
  });

  test('后台停滞只记账不打断：不 cancel、不重投，任务继续等', () async {
    // 20 号问题 C 的钉子。旧行为「停滞就 cancel + 重投」是为前台 HttpClient
    // 写的（那条路有 .part + Range，重投是续传）；搬到
    // `URLSessionConfiguration.background` 上就变成每 30 秒把已下的十几 MB
    // 扔掉重来，900 MB 的包永远爬不过第一个 12 MB（真机 diag.log：
    // `24.0% → 24.8% → 24.9%`）。
    //
    // 所以这里钉两件事：**系统没报错之前不许 cancel、不许重投**。
    mute = true;   // 只排队、绝不回事件 —— 就是「任务挂住」的现场
    final a = List<int>.generate(4096, (i) => i % 97);
    final dl = mkDl(retries: 1, bgStall: const Duration(milliseconds: 80));
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;

    await dl.start('pkg');
    // 先等投递落地再计时：全量跑时机器忙，`start()` 返回到真正 enqueue 之间
    // 可能有几十毫秒抖动，直接从 start 之后 sleep 会让「投递次数 == 1」偶发为 0。
    await _until(() => calls.where((c) => c.method == 'bgEnqueue').length >= 1);
    // 足够跨过 5 个阈值（80 ms × 5），旧代码在这里会 cancel 掉再重投。
    await Future<void>.delayed(const Duration(milliseconds: 450));

    final t = dl.task('pkg')!;
    expect(t.state, DlState.downloading,
        reason: '系统既没回调也没报错时，不能自己判失败');
    expect(
      calls.where((c) => c.method == 'bgCancel'),
      isEmpty,
      reason: 'cancel 等于把已下字节扔掉（后台会话没有 Range 续传）',
    );
    expect(
      calls.where((c) => c.method == 'bgEnqueue').length,
      1,
      reason: '停滞不是失败，不许重投',
    );

    // 主动取消再收尾：这条用例是故意"永远在等"的，不先停掉协程，
    // 它会在 tearDown 删目录之后继续建目录。
    dl.cancel('pkg');
    await dl.dispose();
  });

  test('系统真失败仍整文件重下，用尽后 failed 并带原错误码', () async {
    // 与上一条互补：不重投 ≠ 不重试。`didCompleteWithError` 回来的是**真失败**，
    // 那条分支必须保持原样（后台无 Range，只能整文件重下），且错误码要透传。
    mute = true;
    final a = List<int>.generate(4096, (i) => i % 97);
    final dl = mkDl(retries: 1);
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;
    const nid = 'pkg|a.bin';

    await dl.start('pkg');
    await _until(() => calls.where((c) => c.method == 'bgEnqueue').length == 1);

    // 第一次失败 → 应重投（maxRetries=1 → 共 2 次投递）
    pushEvent({
      'id': nid,
      'done': 0,
      'total': a.length,
      'state': 'failed',
      'error': 'net',
    });
    await _until(() => calls.where((c) => c.method == 'bgEnqueue').length == 2);

    // 第二次失败 → 用尽重试
    pushEvent({
      'id': nid,
      'done': 0,
      'total': a.length,
      'state': 'failed',
      'error': 'net',
    });
    final t = await _waitFor(dl, 'pkg', (x) => x.failedOnce);

    expect(t.state, DlState.paused);
    expect(t.failedOnce, isTrue);
    expect(t.error, 'net', reason: '真失败要把系统错误码透传出去，不能吞成 bg_stall');

    await dl.dispose();
  });

  test('回前台对账：锁屏期间已满格但没结算时立刻 done（不等 180s 看门狗）', () async {
    // K80 diag.log 现场：23:19:11 已 100%，Dart isolate 被锁屏冻住，
    // 23:32:46 看门狗才第一次 tick —— 用户盯了 13 分钟「校验中…」。
    final a = List<int>.generate(1024, (i) => i % 251);
    final b = List<int>.generate(2048, (i) => (i * 7) % 253);
    final dl = mkDl();
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length + b.length,
      files: [mkFile('a.bin', a), mkFile('sub/b.bin', b)],
      state: DlState.downloading,
      receivedBytes: a.length + b.length,
    ));
    // 原生其实已经把整包搬进目标目录，只是完成事件没送达 Dart。
    await dl.fileOf('pkg', 'a.bin').parent.create(recursive: true);
    await dl.fileOf('pkg', 'a.bin').writeAsBytes(a);
    await dl.fileOf('pkg', 'sub/b.bin').parent.create(recursive: true);
    await dl.fileOf('pkg', 'sub/b.bin').writeAsBytes(b);

    // 快照 0 条（mock 默认），旧实现在这里直接 return，状态会一直卡住。
    await dl.reconcileNative();
    await _until(() => dl.task('pkg')?.state == DlState.done);

    final t = dl.task('pkg')!;
    expect(t.state, DlState.done);
    expect(t.receivedBytes, a.length + b.length);
    await dl.dispose();
  });

  test('卡 97%：字节全落盘但进度落后时按磁盘真值抬满并结算（K80 vector_estimator）', () async {
    // K80 现场：vector_estimator 一个文件占 46.6%→99.35%，它最后一条完成
    // 事件丢了，Dart 进度永远停在 ~97%，尽管字节早已落盘。三道结算保险都
    // 要求进度 100%，97% 时全部短路 —— 用户只能手动暂停→继续才救回来。
    // 这里压缩成一个小包：a 当作"已落盘的大文件"，receivedBytes 只记到 97%。
    final a = List<int>.generate(10000, (i) => i % 251);
    final b = List<int>.generate(300, (i) => (i * 7) % 253);
    final total = a.length + b.length;
    final shown = (total * 0.97).round(); // 界面卡在 97%，不是满格
    final dl = mkDl();
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: total,
      files: [mkFile('a.bin', a), mkFile('sub/b.bin', b)],
      state: DlState.downloading,
      receivedBytes: shown,
    ));
    // 两个文件都完整落盘且 SHA 正确（事件丢了但字节齐了）。
    await dl.fileOf('pkg', 'a.bin').parent.create(recursive: true);
    await dl.fileOf('pkg', 'a.bin').writeAsBytes(a);
    await dl.fileOf('pkg', 'sub/b.bin').parent.create(recursive: true);
    await dl.fileOf('pkg', 'sub/b.bin').writeAsBytes(b);

    // 旧实现：_settleIfFull 见 receivedBytes<total 直接 return → 永远卡 97%。
    // 新实现：reconcileNative 里 _bumpProgressFromDisk 按磁盘真值抬满再结算。
    await dl.reconcileNative();
    await _until(() => dl.task('pkg')?.state == DlState.done);

    final t = dl.task('pkg')!;
    expect(t.state, DlState.done, reason: '字节已齐，不能因为进度事件丢失就永久卡 97%');
    expect(t.receivedBytes, total, reason: '进度必须被校正到磁盘真值，不能停在 97%');
    await dl.dispose();
  });

  test('暂停→继续进度不倒退：DM 报数虚高 90、真实 .keep 只有 40 时保留 90', () async {
    // K80 实测：暂停瞬间界面 66.9 MB（Dart 记的 e.done 含未落盘缓冲、虚高），
    // 原生 copyPrefix 只拷出真实落盘的 42 MB，继续时按真值重算就掉回 40 MB，
    // 界面 9%→5.7%。字节并没丢（报数领先而已），所以进度必须单调不减。
    final a = List<int>.generate(1000, (i) => i % 251);
    final dl = mkDl();
    final nid = NativeBgTransfer.fileId('pkg', 'a.bin');
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
      state: DlState.paused,
      pausedByUser: true,
      receivedBytes: 90, // 暂停时 Dart 记的虚高值
    ));
    // 原生 .keep 只有 40 字节（真实落盘），Dart 侧却记了虚高的 90。
    keptOffsets = {nid: 40};
    content[dl.fileOf('pkg', 'a.bin').path] = a; // 让它能正常下完，不留残留协程

    await dl.start('pkg');
    // 钳制在重算处执行；给足时间让协程跑到那里（不依赖状态转换的时序）。
    await Future<void>.delayed(const Duration(milliseconds: 400));

    expect(
      dl.task('pkg')!.receivedBytes,
      greaterThanOrEqualTo(90),
      reason: '继续后进度不能从虚高值倒退到真实字节，界面 9%→5.7% 是 bug',
    );
    await dl.dispose();
  });

  test('只增不减：磁盘真值落后界面进度时绝不倒退（iOS 后台空目录）', () async {
    final a = List<int>.generate(2048, (i) => i % 251);
    final dl = mkDl();
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length,
      files: [mkFile('a.bin', a)],
      state: DlState.downloading,
      receivedBytes: 1500, // 原生快照报的进度领先磁盘
    ));
    // 磁盘上一个字节都没有（iOS 后台字节在系统临时目录）。
    await dl.reconcileNative();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      dl.task('pkg')!.receivedBytes,
      1500,
      reason: '磁盘数不到字节时不能把进度抹成 0，否则「已下 62%」会被打回原形',
    );
    await dl.dispose();
  });

  test('P18 卡 99%（MT 现场）：进度停滞超阈值主动对账，别等满格', () async {
    // K80/6105 实测：MT 的 model_int4.onnx.data 一个文件占 98.6%，下完后
    // 最后一条完成事件丢了，进度就钉在 510/517 MB。`_bytesOnDisk` 只扫私有
    // 目录、看门狗只在满格才结算 —— 没有一处会主动问系统「那 7 MB 下完没」。
    // 这里复现：进度停在 99%，系统侧其实已完成（快照 state=done），
    // 断言停滞检测能把它推过 100% 并结算。
    final big = List<int>.generate(9000, (i) => i % 251);
    final s1 = List<int>.generate(700, (i) => i % 97);
    final s2 = List<int>.generate(300, (i) => i % 89);
    final total = big.length + s1.length + s2.length;

    final dl = mkDl(
      finalize: const Duration(seconds: 60),
      stagnant: const Duration(milliseconds: 120), // 测试里把阈值压到毫秒级
    );
    final tf = mkFile('model.onnx.data', big);
    final t1 = mkFile('s1.json', s1);
    final t2 = mkFile('s2.json', s2);
    // 进度停在「大文件已完成 + 两个小文件未开始」= MT 卡 99% 的位置。
    dl.upsert(DlTask(
      id: 'mt',
      url: Uri.parse('https://example.test/mt/manifest.json'),
      sha256: null,
      totalBytes: total,
      files: [tf, t1, t2],
      state: DlState.downloading,
      receivedBytes: big.length,
    ));
    // 大文件已被系统搬到私有目录（字节在、事件丢了）；两个小文件还没落。
    await dl.dirFor('mt').create(recursive: true);
    await dl.fileOf('mt', 'model.onnx.data').writeAsBytes(big);
    // 原生快照：大文件 state=done，两个小文件报 done（模拟系统侧已完成但事件丢）。
    nativeTasks = [
      {'id': 'mt|model.onnx.data', 'done': big.length, 'total': big.length, 'state': 'done', 'error': ''},
      {'id': 'mt|s1.json', 'done': s1.length, 'total': s1.length, 'state': 'done', 'error': ''},
      {'id': 'mt|s2.json', 'done': s2.length, 'total': s2.length, 'state': 'done', 'error': ''},
    ];
    content[dl.fileOf('mt', 's1.json').path] = s1;
    content[dl.fileOf('mt', 's2.json').path] = s2;

    // 直接启动收集器：不点下载（原生侧已经下完，只需要对账把它认下来）。
    await dl.start('mt');
    // 停滞阈值 120ms，看门狗 tick 会连续观察到「不涨」→ 触发 reconcileNative。
    final t = await _waitFor(
      dl,
      'mt',
      (x) => x.state == DlState.done || x.state == DlState.failed || x.failedOnce,
    );

    expect(t.state, DlState.done,
        reason: '系统侧已完成时应被停滞对账认领，而不是永远卡在 99%');
    expect(t.receivedBytes, total, reason: '对账后进度必须到满格');
    expect(
      calls.any((c) => c.method == 'bgState'),
      isTrue,
      reason: '停滞检测必须真的去问了原生快照（bgState）',
    );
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
