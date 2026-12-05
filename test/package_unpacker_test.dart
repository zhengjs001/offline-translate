import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/model_downloader.dart';
import 'package:offline_translate/engine/package_unpacker.dart';

/// 造一个「假装已下载完」的包目录：`model.onnx.xz` + 清单里登记的同名字节数。
Future<int> _writeXzPackage(Directory dir, String name, List<int> payload) async {
  final comp = XZEncoder().encode(payload);
  await File('${dir.path}/$name.xz').writeAsBytes(comp);
  return comp.length;
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pkg_unpack_');
  });

  tearDown(() async {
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
