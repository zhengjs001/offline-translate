/// Supertonic-3 的文本侧处理：清洗 → 分块 → 码点映射。
///
/// 单独抽出来（不 import flutter / onnxruntime）有两个原因：
/// 1. 这是**音质的地基**。模型收到什么 id 就念什么，ids 错了听起来是「漏字、
///    外国口音、念不出重音」，但不会报错 —— 不单测根本发现不了。
/// 2. 纯 Dart 才能用 `dart run` 直接和官方 Python 实现逐 id 对拍。
///
/// 逻辑逐条移植自官方 `helper.py` 的 `UnicodeProcessor`，顺序不能换。
library;

import 'dart:typed_data';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

class SupertonicText {
  const SupertonicText._();

  /// 官方 `AVAILABLE_LANGS`（去掉 `na`，那是「不限语种」的内部值）。
  static const Set<String> langs = {
    'en', 'ko', 'ja', 'ar', 'bg', 'cs', 'da', 'de', 'el', 'es',
    'et', 'fi', 'fr', 'hi', 'hr', 'hu', 'id', 'it', 'lt', 'lv',
    'nl', 'pl', 'pt', 'ro', 'ru', 'sk', 'sl', 'sv', 'tr', 'uk',
    'vi',
  };

  /// 清洗 + 包语种标签。**NFKD 必须最先做**。
  ///
  /// 码点表里 `é`(U+00E9)、`ñ`(U+00F1)、`ā`(U+0101) 的值是 -1（未训练），
  /// 只有分解后的 `e` + U+0301 才有正常索引。少做这一步，西语/法语/葡语/
  /// 越南语的重音词会整段退化成 unk —— 听起来像漏字，却没有任何报错。
  static String preprocess(String text, String lang) {
    var t = unorm.nfkd(text);

    // 去 emoji。官方用一长串正则区间，这里按码点判：Dart 的 `\u{...}`
    // 必须配 `unicode: true`，漏了会静默不匹配，不如自己判稳。
    t = String.fromCharCodes(t.runes.where((r) => !isEmoji(r)));

    const replacements = {
      '\u2013': '-', // en dash
      '\u2011': '-', // non-breaking hyphen
      '\u2014': '-', // em dash
      '_': ' ',
      '\u201c': '"',
      '\u201d': '"',
      '\u2018': "'",
      '\u2019': "'",
      '\u00b4': "'",
      '`': "'",
      '[': ' ',
      ']': ' ',
      '|': ' ',
      '/': ' ',
      '#': ' ',
      '\u2192': ' ',
      '\u2190': ' ',
    };
    for (final e in replacements.entries) {
      t = t.replaceAll(e.key, e.value);
    }
    t = t.replaceAll(RegExp(r'[♥☆♡©\\]'), '');

    t = t.replaceAll('@', ' at ');
    t = t.replaceAll('e.g.,', 'for example, ');
    t = t.replaceAll('i.e.,', 'that is, ');

    // 标点前的空格去掉（"hello ," → "hello,"）。
    for (final p in const [',', '.', '!', '?', ';', ':', "'"]) {
      t = t.replaceAll(' $p', p);
    }
    // 重复引号压缩。用 while 是因为 `""""` 一次 replaceAll 只会去掉一半。
    while (t.contains('""')) {
      t = t.replaceAll('""', '"');
    }
    while (t.contains("''")) {
      t = t.replaceAll("''", "'");
    }
    while (t.contains('``')) {
      t = t.replaceAll('``', '`');
    }
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();

    // 没有句末标点就补一个：模型靠它判断句子结束，缺了会拖尾音。
    if (!RegExp(r'''[.!?;:,'")\]}…。」』】〉》›»]$''').hasMatch(t)) {
      t += '.';
    }
    return '<$lang>$t</$lang>';
  }

  /// 文本 → 模型 embedding 行号。
  ///
  /// **-1 要原样保留**：码点表里未训练的字符是 -1，ORT 的 Gather 对负索引
  /// 取末行，官方就靠这个当 unk。换成 0 会让所有生僻字共用第 0 行 ——
  /// 念出来是一串固定的怪音，而且不会有任何报错。
  static Int64List encode(String text, String lang, Int32List indexer) {
    final pre = preprocess(text, lang);
    final runes = pre.runes.toList();
    final ids = Int64List(runes.length);
    var n = 0;
    for (final cp in runes) {
      // 超出 BMP 的码点（emoji 已删净，剩下的是罕见 CJK 扩展）查不到表。
      ids[n++] = cp < 65536 ? indexer[cp] : -1;
    }
    return n == ids.length ? ids : Int64List.sublistView(ids, 0, n);
  }

  /// 官方 emoji 区间的合并版。原来十几个区间里有几段是相邻/重叠的，
  /// 合并成三段判定更快，覆盖面不变（多了 1F650–1F67F 这类零散段）。
  static bool isEmoji(int r) =>
      (r >= 0x1F300 && r <= 0x1FAFF) ||
      (r >= 0x1F1E6 && r <= 0x1F1FF) ||
      (r >= 0x2600 && r <= 0x27BF);

  /// 按句切分 + 累积到 [maxLen]。
  ///
  /// 断句规则与官方一致：**只在「英文句末标点 + 空白」处断**。中文/日文的
  /// 「。」后面没有空格，用零宽正则切分在 Dart 里不生效；更要紧的是
  /// `12.50`、`3.5%` 这类小数会被 `[.!?]` 从中间劈开，念成「十二点五十」。
  ///
  /// 超长段（日语长句、无标点长文）走硬切，但**优先落在标点或空格后**，
  /// 避免把单词从中间劈开 —— 劈开的后果是前半段末尾缺尾音、后半段开头
  /// 冒出一个孤立的辅音。
  static List<String> chunk(String text, int maxLen) {
    final sentences = text
        .split(RegExp(r'(?<=[.!?])\s+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty);

    final out = <String>[];
    final buf = StringBuffer();
    void flush() {
      if (buf.isNotEmpty) {
        out.add(buf.toString());
        buf.clear();
      }
    }

    for (var s in sentences) {
      while (s.length > maxLen) {
        flush();
        var cut = maxLen;
        final window = s.substring(0, maxLen);
        final at = window.lastIndexOf(RegExp(r'[。！？；，、\s]'));
        // 只在后半段找到标点时才用它，否则切点会退得太靠前（一段变两句）。
        if (at >= maxLen ~/ 2) cut = at + 1;
        out.add(s.substring(0, cut).trim());
        s = s.substring(cut).trim();
      }
      if (s.isEmpty) continue;
      if (buf.length + s.length > maxLen) flush();
      if (buf.isNotEmpty) buf.write(' ');
      buf.write(s);
    }
    flush();
    return out;
  }
}
