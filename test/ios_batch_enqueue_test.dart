import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/native_bg_transfer.dart';

/// A+ 专属用例：
///   1. **单文件失败不拖垮整批** —— 13.5 的第四个坑；
///   2. 暂停 / 取消要覆盖整批 —— 只停当前那个的话，用户按了暂停后台还在下。
///
/// 用假的 `kunjingai/bg` 通道演原生，不碰真机：这里要验的是「投递几次、
/// 谁在等谁、进度怎么合」，正是批量改造最容易错的地方。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const callChannel = MethodChannel(NativeBgTransfer.channelName);
  const eventChannel = MethodChannel(NativeBgTransfer.eventsName);

  late Directory tmp;
  late List<MethodCall> calls;

  /// 每个 nid 被 enqueue 过几次（用于断言「只重投出错的那一个」）。
  late Map<String, int> enqueued;

  /// 内容表：dest → 字节。原生按它落盘并回 done。
  late Map<String, List<int>> content;

  /// 故意失败一次的 nid 集合（第一次投递回 failed，之后正常）。
  late Set<String> failOnce;

  void pushEvent(Map<String, Object?> payload) {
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
        'id': id, 'done': data.length, 'total': data.length,
        'state': 'done', 'error': '',
      });
    });
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('batch');
    calls = [];
    enqueued = {};
    content = {};
    failOnce = {};

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(callChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'bgEnqueue':
          final files =
              ((call.arguments as Map)['files'] as List).cast<Map>();
          for (final f in files) {
            final id = f['id'] as String;
            final dest = f['dest'] as String;
            final n = (enqueued[id] ?? 0) + 1;
            enqueued[id] = n;
            final data = content[dest];
            if (data == null) continue;
            if (failOnce.contains(id) && n == 1) {
              // 第一次投递就报错（模拟这个文件的 CDN 边缘挂了）。
              Timer.run(() => pushEvent({
                    'id': id, 'done': 0, 'total': data.length,
                    'state': 'failed', 'error': 'bg_404',
                  }));
              continue;
            }
            answer(id, data, dest);
          }
          return {'queued': files.length, 'skipped': 0, 'active': files.length};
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

  ModelDownloader mkDl() => ModelDownloader(
        rootDir: tmp,
        bgTransfer: NativeBgTransfer(),
        maxRetries: 1,
        stallTimeout: const Duration(seconds: 30),
        noticeThrottle: Duration.zero,
      );

  test('单文件失败只重投它自己（批量投递 + 仅它重投 = 2 次；另一个 1 次）', () async {
    final a = List<int>.generate(3000, (i) => i % 251);
    final b = List<int>.generate(1500, (i) => (i * 7) % 253);
    final dl = mkDl();
    dl.upsert(DlTask(
      id: 'pkg',
      url: Uri.parse('https://example.test/pkg/manifest.json'),
      sha256: null,
      totalBytes: a.length + b.length,
      files: [mkFile('a.bin', a), mkFile('sub/b.bin', b)],
    ));
    content[dl.fileOf('pkg', 'a.bin').path] = a;
    content[dl.fileOf('pkg', 'sub/b.bin').path] = b;
    failOnce.add('pkg|a.bin');

    await dl.start('pkg');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      final t = dl.task('pkg');
      if (t != null && (t.state == DlState.done || t.state == DlState.failed)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    final t = dl.task('pkg')!;
    expect(t.state, DlState.done);
    expect(enqueued['pkg|a.bin'], 2, reason: '出错的：批量那次 + 一次重投');
    expect(enqueued['pkg|sub/b.bin'], 1, reason: '正常的：只有批量投递那一次');
    await dl.dispose();
  });
}
