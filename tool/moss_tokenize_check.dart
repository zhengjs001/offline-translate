/// 校验 Dart 侧 SentencePiece 与官方 Python `sp.encode` 是否逐 id 一致。
///
/// 用法：`dart run tool/moss_tokenize_check.dart <tokenizer.model> <cases.json>`
/// 输出：每行一个 JSON，`{"text": ..., "ids": [...]}`，供 Python 侧比对。
library;
import 'dart:convert';
import 'dart:io';

import 'package:dart_sentencepiece_tokenizer/dart_sentencepiece_tokenizer.dart';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('usage: moss_tokenize_check.dart <tokenizer.model> <cases.json>');
    exitCode = 2;
    return;
  }
  final tok = SentencePieceTokenizer.fromModelFileSync(args[0]);
  final cases = (jsonDecode(File(args[1]).readAsStringSync()) as List).cast<String>();
  for (final text in cases) {
    final enc = tok.encode(text);
    stdout.writeln(jsonEncode({'text': text, 'ids': enc.ids.toList()}));
  }
}
