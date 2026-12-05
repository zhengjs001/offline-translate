// xz 解码基准：验证纯 Dart 解 78 MB 要多久（决定资源包是否值得用 xz）。
//
// 用法：dart run tool/tts/xz_bench.dart <file.xz> [轮数]
import 'dart:io';

import 'package:archive/archive.dart';

void main(List<String> args) {
  final path = args.isEmpty ? '../.tmp_tts/model.onnx.xz' : args[0];
  final rounds = args.length > 1 ? int.parse(args[1]) : 2;

  final comp = File(path).readAsBytesSync();
  stdout.writeln('压缩包 ${(comp.length / 1e6).toStringAsFixed(2)} MB');

  for (var i = 0; i < rounds; i++) {
    final sw = Stopwatch()..start();
    final out = XZDecoder().decodeBytes(comp);
    sw.stop();
    final mbs = out.length / 1e6 / (sw.elapsedMilliseconds / 1000);
    stdout.writeln(
      '第 ${i + 1} 轮: 解出 ${(out.length / 1e6).toStringAsFixed(2)} MB, '
      '${sw.elapsedMilliseconds} ms, ${mbs.toStringAsFixed(1)} MB/s',
    );
  }
}
