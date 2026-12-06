import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';
import 'package:kunjingai_offline_translate/src/engine/package_unpacker.dart';

/// 造一个「假装已下载完」的包目录：`model.onnx.xz` + 清单里登记的同名字节数。
Future<int> _writeXzPackage(Directory dir, String name, List<int> payload) async {
  final comp = XZEncoder().encode(payload);
  await File('${dir.path}/$name.xz').writeAsBytes(comp);
  return comp.length;
}

void main() {
  late Directory root;

  setUp(() async {
    // `compute` 依赖 isolate 回包，flutter_test 的 zone 收不到 —— 不替换执行器
    // 的话每次 await 都会挂到 30 秒超时，看起来像「解压坏了」。
    // 替换后仍然调用生产的 decodeXzToFile，只是不跨 isolate。
    PackageUnpacker.debugDecodeRunner =
        (args) async => decodeXzToFile(args);
    root = await Directory.systemTemp.createTemp('pkg_unpack_');
  });

  tearDown(() async {
    PackageUnpacker.debugDecodeRunner = null;
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('ensure 解压 .xz、删掉压缩包并写清单', () async {
    // ensure 不负责建目录（目录由下载器创建），这里先造出来
    final dir = Directory('${root.path}/p')..createSync(recursive: true);
    final payload = List<int>.generate(200000, (i) => i % 251);
    final compSize = await _writeXzPackage(dir, 'model.onnx', payload);

    final n = await PackageUnpacker.ensure(dir);
    expect(n, 1);

    final out = File('${dir.path}/model.onnx');
    expect(await out.exists(), isTrue);
    expect(await out.length(), payload.length);
    expect(await out.readAsBytes(), payload);

    // 压缩包必须被删掉：留着就白占 78 MB（下载省下的又被磁盘吃掉）。
    expect(await File('${dir.path}/model.onnx.xz').exists(), isFalse);

    final marker = await PackageUnpacker.readMarker(dir);
    expect(marker['model.onnx.xz']?.path, 'model.onnx');
    expect(marker['model.onnx.xz']?.size, payload.length);
    expect(compSize, greaterThan(0));
  });

  test('ensure 幂等：没有 .xz 时返回 0，不重复解压', () async {
    final dir = Directory('${root.path}/p')..createSync(recursive: true);
    await _writeXzPackage(dir, 'a.bin', List<int>.filled(1000, 7));

    expect(await PackageUnpacker.ensure(dir), 1);
    expect(await PackageUnpacker.ensure(dir), 0);
    expect(await File('${dir.path}/a.bin').length(), 1000);
  });

  test('only 过滤：只解指定文件', () async {
    final dir = Directory('${root.path}/p')..createSync(recursive: true);
    await _writeXzPackage(dir, 'want.bin', List<int>.filled(500, 1));
    await _writeXzPackage(dir, 'skip.bin', List<int>.filled(500, 2));

    expect(await PackageUnpacker.ensure(dir, only: ['want.bin.xz']), 1);
    expect(await File('${dir.path}/want.bin').exists(), isTrue);
    expect(await File('${dir.path}/skip.bin.xz').exists(), isTrue);
  });

  test('并发 ensure：同一目录只解一次，后来者复用同一个 Future', () async {
    // 回归点：下载器在任务置 done 后 fire-and-forget 解一遍，用户此时点播报
    // 又会走 resolveModelDir → ensure。两个 isolate 同时写 model.onnx.part
    // 会互相覆盖、或 rename 时源文件已被对方删掉 → 解压失败，包永远缺文件。
    final dir = Directory('${root.path}/p')..createSync(recursive: true);
    final payload = List<int>.generate(300000, (i) => (i * 13) % 256);
    await _writeXzPackage(dir, 'model.onnx', payload);

    final results = await Future.wait([
      PackageUnpacker.ensure(dir),
      PackageUnpacker.ensure(dir),
      PackageUnpacker.ensure(dir),
    ]);

    // 三个调用拿到的是**同一个** Future，所以都返回 1（都等到那次解压完成）。
    // 关键不是谁返回了什么，而是：没有三个 isolate 各解一遍 —— 否则
    // `model.onnx.part` 会互相覆盖，下面的内容比对就会挂。
    expect(results, everyElement(1), reason: '并发方共享同一次解压结果');

    final out = File('${dir.path}/model.onnx');
    expect(await out.readAsBytes(), payload, reason: '内容必须完整，不能是半个文件');
    expect(await File('${dir.path}/model.onnx.part').exists(), isFalse);

    // 解完之后再调还是 0（幂等没有被并发逻辑破坏）。
    expect(await PackageUnpacker.ensure(dir), 0);
  });

  test('restore：已解压的包保持 done，不会被打回 idle 重下', () async {
    final id = 'tts.demo';
    final dir = Directory('${root.path}/$id')..createSync(recursive: true);
    final payload = List<int>.generate(50000, (i) => (i * 7) % 256);
    final compSize = await _writeXzPackage(dir, 'model.onnx', payload);

    // 模拟下载完成后解压：压缩包被删除，只剩解压产物 + 清单。
    await PackageUnpacker.ensure(dir);

    final task = {
      'id': id,
      'url': 'http://127.0.0.1:1/packages/tts/demo/1.0.0/manifest.json',
      'sha256': null,
      'totalBytes': compSize,
      'state': 'done',
      'receivedBytes': compSize,
      'error': null,
      'files': [
        {'path': 'model.onnx.xz', 'size': compSize, 'sha256': ''},
      ],
    };
    await File('${root.path}/_tasks.json').writeAsString(jsonEncode([task]));

    final dl = ModelDownloader(rootDir: root);
    dl.upsert(DlTask.fromJson(task));
    await dl.restore();

    final t = dl.task(id);
    expect(t, isNotNull);
    // 关键回归：压缩包已被删除，但解压产物在 —— 不能判成未完成。
    expect(t!.state, DlState.done, reason: '已解压的包不应回退成待下载');
    expect(t.receivedBytes, compSize);

    await dl.dispose();
  });
}
