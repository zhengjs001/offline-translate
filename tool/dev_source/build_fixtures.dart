// 生成本地联调用的资源包夹具（W8 真机联调前置）。
//
// 用法：
//   dart run tool/dev_source/build_fixtures.dart [输出目录]
//   默认输出到 tool/dev_source/out
//
// 产物结构与线上仓库一致：
//   out/packages/<kind>/<pkg>/<version>/manifest.json
//   out/packages/<kind>/<pkg>/<version>/<文件...>
//
// 每个包只造 2 个小文件（默认 192KB/256KB），体积小、校验快，
// 用来验证「拉 manifest → 逐文件下载 → SHA256 → 落盘原子改名」整条链路。
// 真实体积与校验值以 manifest 为准，index 里的 totalBytes 只是预估。
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const _defaultFileSizes = [192 * 1024, 256 * 1024];

Future<void> main(List<String> args) async {
  final outDir = Directory(args.isNotEmpty ? args.first : 'tool/dev_source/out');
  if (outDir.existsSync()) outDir.deleteSync(recursive: true);
  outDir.createSync(recursive: true);

  // 以 App 内置 index 为准，保证 manifest 路径与实际请求一致，避免两处漂移。
  final indexFile = File('assets/index/stable.json');
  if (!indexFile.existsSync()) {
    stderr.writeln('找不到 assets/index/stable.json，请在 flutter_app 根目录执行');
    exit(1);
  }
  final index = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
  final packages = (index['packages'] as List).cast<Map<String, dynamic>>();

  final written = <String>[];
  for (final pkg in packages) {
    final id = pkg['id'] as String;
    final manifestRel = pkg['manifest'] as String;
    final pkgDir = Directory('${outDir.path}/${_dirname(manifestRel)}');
    pkgDir.createSync(recursive: true);

    final files = <Map<String, dynamic>>[];
    for (var i = 0; i < _defaultFileSizes.length; i++) {
      final name = 'part-$i.bin';
      final bytes = _pseudoRandom(_defaultFileSizes[i], seed: '$id/$name');
      File('${pkgDir.path}/$name').writeAsBytesSync(bytes);
      files.add({
        'path': name,
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      });
    }

    final manifest = {
      'packageId': id,
      'version': pkg['version'] ?? '1.0.0',
      'files': files,
    };
    File('${outDir.path}/$manifestRel')
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(manifest));
    final total = files.fold<int>(0, (s, f) => s + (f['size'] as int));
    written.add('$id  ${files.length} 文件 / ${(total / 1024).toStringAsFixed(0)} KB');
  }

  stdout.writeln('夹具已生成：${outDir.absolute.path}');
  for (final w in written) {
    stdout.writeln('  - $w');
  }
  stdout.writeln('启动本地源：python tool/dev_source/serve.py --dir ${outDir.path} --port 8080');
}

String _dirname(String relPath) {
  final i = relPath.lastIndexOf('/');
  return i < 0 ? '' : relPath.substring(0, i);
}

/// 确定性伪随机：同一 (seed, 长度) 每次生成相同字节，便于重复校验。
Uint8List _pseudoRandom(int length, {required String seed}) {
  final rnd = Random(seed.hashCode);
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rnd.nextInt(256);
  }
  return out;
}
