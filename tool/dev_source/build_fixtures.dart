// 生成本地联调用的资源包夹具（W8 真机联调前置）。
//
// 用法：
//   dart run tool/dev_source/build_fixtures.dart [输出目录] [每个文件的 MB，逗号分隔]
//   dart run tool/dev_source/build_fixtures.dart                       # 默认 0.1875/0.25 MB
//   dart run tool/dev_source/build_fixtures.dart out 24,16            # 验续传用大文件
//   默认输出到 tool/dev_source/out
//
// 产物结构与线上仓库一致：
//   out/packages/<kind>/<pkg>/<version>/manifest.json
//   out/packages/<kind>/<pkg>/<version>/<文件...>
//
// 小文件用于快速验证「拉 manifest → 逐文件下载 → SHA256 → 落盘原子改名」；
// 大文件（几十 MB）用于在真机上看到真实进度条、并把「暂停 / 续传」跑出来。
// 真实体积与校验值以 manifest 为准，index 里的 totalBytes 只是预估。
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

List<int> _parseSizes(List<String> args) {
  if (args.length < 2) return const [192 * 1024, 256 * 1024];
  final mb = args[1].split(',').map((s) => double.tryParse(s.trim()) ?? 0).toList();
  final out = [
    for (final m in mb)
      if (m > 0) (m * 1024 * 1024).round(),
  ];
  return out.isEmpty ? const [192 * 1024, 256 * 1024] : out;
}

Future<void> main(List<String> args) async {
  final outDir = Directory(args.isNotEmpty ? args.first : 'tool/dev_source/out');
  final sizes = _parseSizes(args);
  if (outDir.existsSync()) outDir.deleteSync(recursive: true);
  outDir.createSync(recursive: true);

  // 以 App 内置 index 为准，保证 manifest 路径与实际请求一致，避免两处漂移。
  final indexFile = File('packages/kunjingai_offline_translate/assets/index/stable.json');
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
    for (var i = 0; i < sizes.length; i++) {
      final name = 'part-$i.bin';
      final bytes = _pseudoRandom(sizes[i], seed: '$id/$name');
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
///
/// 先造 64KB 随机块再重复填充，每块首字节混入块序号。
/// 逐字节 `nextInt` 在几十 MB 规模上要跑上亿次，太慢。
Uint8List _pseudoRandom(int length, {required String seed}) {
  final rnd = Random(seed.hashCode);
  final block = Uint8List(64 * 1024);
  for (var i = 0; i < block.length; i++) {
    block[i] = rnd.nextInt(256);
  }
  final out = Uint8List(length);
  var off = 0;
  var n = 0;
  while (off < length) {
    final take = min(block.length, length - off);
    out.setRange(off, off + take, block);
    out[off] = n & 0xff; // 每块首字节加序号，避免整包退化成重复块
    off += take;
    n++;
  }
  return out;
}
