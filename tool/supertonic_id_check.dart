/// 校验 Dart 侧 Supertonic 文本处理与官方 Python `UnicodeProcessor` 是否逐 id 一致。
///
/// 用法：`dart run tool/supertonic_id_check.dart <unicode_indexer.json> <cases.json>`
/// 输出：每行一个 JSON `{"i":n,"text":...,"ids":[...]}`，供 Python 侧逐条比对。
///
/// 为什么值得单独对拍：ids 错了模型不会报错，只会「漏字 / 带外国口音 / 重音
/// 念不出来」，真机上听起来像音质问题，实际是预处理问题，极难回查。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kunjingai_offline_translate/src/engine/tts/supertonic_text.dart';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln(
      'usage: supertonic_id_check.dart <unicode_indexer.json> <cases.json>',
    );
    exit(2);
  }

  final raw = jsonDecode(File(args[0]).readAsStringSync()) as List;
  final indexer = Int32List(65536);
  final n = raw.length < 65536 ? raw.length : 65536;
  for (var i = 0; i < n; i++) {
    indexer[i] = (raw[i] as num).toInt();
  }
  for (var i = n; i < 65536; i++) {
    indexer[i] = -1;
  }

  final cases = jsonDecode(File(args[1]).readAsStringSync()) as List;
  for (var i = 0; i < cases.length; i++) {
    final c = cases[i] as Map;
    final text = c['text'] as String;
    final lang = c['lang'] as String;
    final ids = SupertonicText.encode(text, lang, indexer);
    stdout.writeln(jsonEncode({'i': i, 'text': text, 'ids': ids.toList()}));
  }
}
