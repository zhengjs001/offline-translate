import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// Qwen3 的 BPE 分词器（读资源包里的 `tokenizer.json`）。
///
/// 为什么自己写而不用插件：Qwen3 的 `tokenizer.json` 是 HF Tokenizers 的原生
/// 格式（byte-level BPE + 正则预切分），Flutter 侧没有等价实现；而 MT 与 ASR
/// 用的词表**不是同一个文件**（ASR 那边是 `vocab.json`，只够解码，编不了码）。
///
/// 三条实现要点：
/// 1. **预切分正则必须逐字照搬** `tokenizer.json` 里的 pattern。少一个分支
///    （比如 `\s+(?!\S)`）就会把跨词的字节并成一个 token，模型看到的是另一种
///    文本，译文会莫名偏移。
/// 2. **NFC 归一化**：`tokenizer.json` 的 normalizer 是 NFC。中文标点、法德
///    重音字符在 NFD 输入下字节不同，会落到完全不同的 token 上。
/// 3. **解析不经过 `jsonDecode`**：11 MB 的 JSON 会展开成几十万个临时对象，
///    在 4 GB 机型上叠加 768 MB 模型时会把峰值推过 jetsam 线。这里用顺序扫描
///    只取 `vocab` / `merges` / `added_tokens` 三块，峰值只有几张表的体量。
/// 4. **`added_tokens` 必须当原子 token**：`<|im_start|>` / `<|im_end|>` /
///    `<think>` / `</think>` 这些 id（151643~151668）不在 `vocab` 里，而是单独
///    一段。早期版本只扫 `vocab` + `merges`，于是整段 chat 标记被当普通文本切成
///    `<`、`|`、`im`、`_end`… 模型看到的是字面量乱码，行为是**接着往下续写**
///    （吐出 `</|im_end|>`、`assistant:` 和几十个 `</thinks>`），不是翻译。
class QwenTokenizer {
  QwenTokenizer._(this._vocab, this._merges, this._added);

  final Map<String, int> _vocab;

  /// 合并规则：`"左 右" → 优先级`（数字越小越先合并）。
  ///
  /// 用空格拼 key 是安全的：byte-level 映射把真正的空格字节换成了 `Ġ`，
  /// token 里不会出现 ASCII 空格。
  final Map<String, int> _merges;

  /// `added_tokens`：内容 → id（`<|im_start|>` 等）。编码时按原子匹配。
  final Map<String, int> _added;

  /// 长串在前，保证 `<|im_end|>` 不会被更短的 `<` 之类抢先匹配。
  late final List<String> _addedByLen = () {
    final keys = _added.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    return keys;
  }();

  int get vocabSize => _vocab.length;

  /// 合并规则条数（自检用：官方 `tokenizer.json` 是 151387 条）。
  int get mergeCount => _merges.length;

  /// 特殊 token 条数（自检用：官方是 26 条）。
  int get addedCount => _added.length;

  /// 从磁盘读 `tokenizer.json`。
  static Future<QwenTokenizer> load(String path) async {
    final raw = await File(path).readAsString();
    return parse(raw);
  }

  /// 从 JSON 文本构造（测试直接喂字符串）。
  static QwenTokenizer parse(String raw) {
    final vocabStart = raw.indexOf('"vocab"');
    if (vocabStart < 0) throw const FormatException('tokenizer.json 缺少 vocab');
    var i = raw.indexOf('{', vocabStart);
    final vocab = <String, int>{};
    i++;
    while (i < raw.length) {
      if (raw.codeUnitAt(i) == 0x7D) break; // }
      if (raw.codeUnitAt(i) != 0x22) {
        i++;
        continue;
      }
      final (key, next) = _readString(raw, i);
      i = next;
      while (i < raw.length && raw.codeUnitAt(i) != 0x3A) {
        i++; // 冒号
      }
      i++;
      while (i < raw.length && _isSpace(raw.codeUnitAt(i))) {
        i++;
      }
      final numStart = i;
      while (i < raw.length && raw.codeUnitAt(i) != 0x2C && raw.codeUnitAt(i) != 0x7D) {
        i++;
      }
      final n = int.tryParse(raw.substring(numStart, i));
      if (n != null) vocab[key] = n;
      if (i < raw.length && raw.codeUnitAt(i) == 0x2C) i++;
    }

    final mergesStart = raw.indexOf('"merges"');
    if (mergesStart < 0) throw const FormatException('tokenizer.json 缺少 merges');
    final merges = <String, int>{};
    var rank = 0;
    var j = raw.indexOf('[', mergesStart);
    // 每条是 `["左", "右"]`。**不能遇到第一个 `]` 就收工** —— 那是这对的收尾，
    // 不是数组的收尾；早先按 `]` 判断，151387 条规则只解析出 1 条，BPE 退化成
    // 逐字节查表（中文整句变成一串碎片 id）。
    while (true) {
      final open = raw.indexOf('[', j + 1);
      if (open < 0) break;
      final (a, n1) = _readString(raw, raw.indexOf('"', open));
      final (b, n2) = _readString(raw, raw.indexOf('"', n1));
      merges['$a $b'] = rank++;
      j = n2;
    }

    return QwenTokenizer._(vocab, merges, _parseAdded(raw));
  }

  /// 扫 `added_tokens` 数组：每条是
  /// `{"id":151644,"content":"<|im_start|>",...,"special":true}`
  ///
  /// 只取 `id` 与 `content`；`special` / `lstrip` / `normalized` 这些开关对本
  /// 模型全是默认值，不参与判定。
  static Map<String, int> _parseAdded(String raw) {
    final out = <String, int>{};
    final head = raw.indexOf('"added_tokens"');
    if (head < 0) return out;
    var p = raw.indexOf('[', head);
    if (p < 0) return out;
    while (true) {
      final objStart = raw.indexOf('{', p + 1);
      if (objStart < 0) break;
      final arrEnd = raw.indexOf(']', p + 1);
      if (arrEnd >= 0 && arrEnd < objStart) break; // 数组已收尾
      final objEnd = raw.indexOf('}', objStart);
      if (objEnd < 0) break;
      final idAt = raw.indexOf('"id"', objStart);
      final cAt = raw.indexOf('"content"', objStart);
      if (idAt < 0 || cAt < 0 || idAt > objEnd || cAt > objEnd) break;
      var k = raw.indexOf(':', idAt) + 1;
      while (k < objEnd && _isSpace(raw.codeUnitAt(k))) {
        k++;
      }
      var e = k;
      while (e < objEnd && raw.codeUnitAt(e) != 0x2C) {
        e++;
      }
      final id = int.tryParse(raw.substring(k, e).trim());
      final quote = raw.indexOf('"', raw.indexOf(':', cAt) + 1);
      if (quote > 0 && quote < objEnd) {
        final (content, _) = _readString(raw, quote);
        if (id != null && content.isNotEmpty) out[content] = id;
      }
      p = objEnd;
    }
    return out;
  }

  static bool _isSpace(int c) => c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09;

  /// 读一个 JSON 字符串（`i` 指向开引号），返回内容与结束后的位置。
  static (String, int) _readString(String s, int i) {
    i++; // 跳过开引号
    final sb = StringBuffer();
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (c == 0x22) {
        i++;
        break;
      }
      if (c != 0x5C) {
        sb.writeCharCode(c);
        i++;
        continue;
      }
      // 转义：vocab 的 key 里必然出现 `\"` 与 `\\`（映射表保留了 ASCII 可打印字符）。
      i++;
      final e = s.codeUnitAt(i);
      switch (e) {
        case 0x22:
          sb.write('"');
          i++;
        case 0x5C:
          sb.write(r'\');
          i++;
        case 0x2F:
          sb.write('/');
          i++;
        case 0x62:
          sb.write('\b');
          i++;
        case 0x66:
          sb.write('\f');
          i++;
        case 0x6E:
          sb.write('\n');
          i++;
        case 0x72:
          sb.write('\r');
          i++;
        case 0x74:
          sb.write('\t');
          i++;
        case 0x75:
          final hex = s.substring(i + 1, i + 5);
          sb.writeCharCode(int.parse(hex, radix: 16));
          i += 5;
        default:
          sb.writeCharCode(e);
          i++;
      }
    }
    return (sb.toString(), i);
  }

  // ---------------------------------------------------------------------------
  // byte-level 映射（GPT-2 的 bytes_to_unicode）
  //
  // 把 256 个字节一一映射到「可见字符」上：可打印区间原样保留，其余
  // （控制字符、0x7F 之后的部分）顺次映射到 0x100 之后的码位。编解码必须
  // 严格互逆，否则同一段文本会在编码与解码两侧得到不同字节。
  // ---------------------------------------------------------------------------
  static final Map<int, String> _byteToChar = _buildByteToChar();
  static final Map<int, int> _charToByte = {
    for (final e in _byteToChar.entries) e.value.codeUnitAt(0): e.key,
  };

  static Map<int, String> _buildByteToChar() {
    final bs = <int>[
      for (var b = 0x21; b <= 0x7E; b++) b,
      for (var b = 0xA1; b <= 0xAC; b++) b,
      for (var b = 0xAE; b <= 0xFF; b++) b,
    ];
    final cs = <int>[...bs];
    var n = 0;
    for (var b = 0; b < 256; b++) {
      if (!bs.contains(b)) {
        bs.add(b);
        cs.add(256 + n);
        n++;
      }
    }
    return {for (var i = 0; i < bs.length; i++) bs[i]: String.fromCharCode(cs[i])};
  }

  /// 预切分正则：**逐字**抄自 `tokenizer.json` 的 `pre_tokenizer.pattern`。
  static final RegExp _split = RegExp(
    r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+",
    unicode: true,
  );

  /// 文本 → token id 列表。
  ///
  /// 先按 `added_tokens` 把文本切成「普通段 / 特殊 token」交替的片段：特殊
  /// token 直接出它的 id，普通段各走一遍 BPE。**每段独立预切分**是 HF
  /// Tokenizers 的做法（`AddedVocabulary::extract_and_normalize`），不能先把
  /// 整串切好再拼 —— 预切分正则里有 `\s+(?!\S)` 这种看右侧字符的分支，跨过
  /// 特殊 token 边界后结论会变。
  List<int> encode(String text) {
    if (text.isEmpty) return const [];
    final normalized = unorm.nfc(text);
    final out = <int>[];
    if (_added.isEmpty) {
      _encodePlain(normalized, out);
      return out;
    }
    var i = 0;
    var plainStart = 0;
    while (i < normalized.length) {
      final hit = _matchAddedAt(normalized, i);
      if (hit == null) {
        i++;
        continue;
      }
      if (plainStart < i) _encodePlain(normalized.substring(plainStart, i), out);
      out.add(_added[hit]!);
      i += hit.length;
      plainStart = i;
    }
    if (plainStart < normalized.length) {
      _encodePlain(normalized.substring(plainStart), out);
    }
    return out;
  }

  /// 在 [at] 处能否匹配到一个特殊 token（取最长的那条，保证
  /// `</think>` 不会被更短的候选抢走）。
  String? _matchAddedAt(String s, int at) {
    if (s.codeUnitAt(at) != 0x3C) return null; // 只可能是 '<'
    for (final t in _addedByLen) {
      if (s.startsWith(t, at)) return t;
    }
    return null;
  }

  /// 普通文本 → token id（预切分 + 逐片 BPE）。
  void _encodePlain(String text, List<int> out) {
    for (final m in _split.allMatches(text)) {
      final piece = m[0]!;
      if (piece.isEmpty) continue;
      _encodePiece(piece, out);
    }
  }

  void _encodePiece(String piece, List<int> out) {
    // 先做字节映射，再查整词：**词表的 key 是映射后的字符串**，不是原文。
    // 早期版本在这之前用原文查表，中文永远查不到（UTF-8 字节与映射字符不同），
    // 于是整句退化成逐字节 id —— 模型读到的是一串碎字节，译文必然跑偏。
    final mapped = StringBuffer();
    for (final b in utf8.encode(piece)) {
      mapped.write(_byteToChar[b]!);
    }
    final whole = _vocab[mapped.toString()];
    if (whole != null) {
      out.add(whole);
      return;
    }
    final symbols = <String>[];
    final s = mapped.toString();
    for (var i = 0; i < s.length; i++) {
      symbols.add(s[i]);
    }
    if (symbols.isEmpty) return;
    _merge(symbols);
    for (final s in symbols) {
      final id = _vocab[s];
      if (id != null) {
        out.add(id);
        continue;
      }
      // 极端兜底：合并结果不在词表里（理论上不会发生）。逐字节写回，
      // 至少保证不丢字 —— 丢一个字节会产出非法 UTF-8，译文直接变乱码。
      for (var k = 0; k < s.length; k++) {
        final single = _vocab[s[k]];
        if (single != null) out.add(single);
      }
    }
  }

  void _merge(List<String> symbols) {
    if (symbols.length < 2) return;
    while (true) {
      var bestRank = 1 << 30;
      var bestAt = -1;
      var best = '';
      for (var i = 0; i < symbols.length - 1; i++) {
        final pair = '${symbols[i]} ${symbols[i + 1]}';
        final r = _merges[pair];
        if (r != null && r < bestRank) {
          bestRank = r;
          bestAt = i;
          best = '${symbols[i]}${symbols[i + 1]}';
        }
      }
      if (bestAt < 0) return;
      symbols[bestAt] = best;
      symbols.removeAt(bestAt + 1);
      if (symbols.length < 2) return;
    }
  }

  /// token id 列表 → 文本。[skip] 里的 id 直接丢弃（特殊 token）。
  String decode(List<int> ids, {Set<int> skip = const {}}) {
    final bytes = BytesBuilder(copy: false);
    for (final id in ids) {
      if (skip.contains(id)) continue;
      final s = _idToToken[id];
      if (s == null) continue;
      for (var i = 0; i < s.length; i++) {
        final b = _charToByte[s.codeUnitAt(i)];
        if (b != null) bytes.addByte(b);
      }
    }
    // allowMalformed：模型偶尔吐出半个多字节字符（贪心解码在 emoji 中间截断），
    // 直接 utf8.decode 会抛异常把整句译文吞掉，宁可显示成替换符。
    return utf8.decode(bytes.takeBytes(), allowMalformed: true);
  }

  /// id → token 字符串（`decode` 用）。
  late final Map<int, String> _idToToken = () {
    final m = <int, String>{};
    _vocab.forEach((k, v) => m[v] = k);
    return m;
  }();
}
