import 'dart:convert';
import 'dart:io';

/// Qwen 的 byte-level BPE 解码（只需要 decode；prompt 是固定的特殊 token 序列）。
///
/// `vocab.json` 的 key 是 GPT-2 的 byte→unicode 映射后的字符串，必须逐字符
/// 反查回字节再整体 UTF-8 解码，否则中文会碎成 `æ` 这种乱码。
class BpeDecoder {
  final Map<int, String> _idToToken;
  final Map<int, int> _unicodeToByte;

  BpeDecoder._(this._idToToken, this._unicodeToByte);

  factory BpeDecoder.fromFiles(String vocabPath) {
    final raw = jsonDecode(File(vocabPath).readAsStringSync()) as Map<String, dynamic>;
    final idToToken = <int, String>{};
    raw.forEach((k, v) => idToToken[(v as num).toInt()] = k);
    return BpeDecoder._(idToToken, _bytesToUnicode());
  }

  String decode(Iterable<int> ids, {Set<int> skip = const {}}) {
    final bytes = <int>[];
    for (final id in ids) {
      if (skip.contains(id)) continue;
      final tok = _idToToken[id];
      if (tok == null) continue;
      for (final r in tok.runes) {
        final b = _unicodeToByte[r];
        if (b != null) bytes.add(b);
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static Map<int, int> _bytesToUnicode() {
    final bs = <int>[
      for (var i = 0x21; i <= 0x7E; i++) i,
      for (var i = 0xA1; i <= 0xAC; i++) i,
      for (var i = 0xAE; i <= 0xFF; i++) i,
    ];
    final cs = List<int>.from(bs);
    var n = 0;
    for (var b = 0; b < 256; b++) {
      if (!bs.contains(b)) {
        bs.add(b);
        cs.add(256 + n);
        n++;
      }
    }
    // unicode codepoint -> byte
    return {for (var i = 0; i < bs.length; i++) cs[i]: bs[i]};
  }
}
