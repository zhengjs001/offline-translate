/// 文本清洗与分片（03 §8.1 管线 A 的第一个节点）。
class TextUtils {
  /// 去换行、多余空格、首尾空白；不改动原文语义。
  static String clean(String input) {
    return input.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// 按最大长度分片：先按句末标点断句，再把句子贪心装入不超过 [maxLength] 的分片；
  /// 单句自身超长时按 [maxLength] 硬切，保证任何一片都不超上限。
  static List<String> chunk(String input, {int maxLength = 500}) {
    final cleaned = clean(input);
    if (cleaned.isEmpty) return const [];
    if (maxLength <= 0) return [cleaned];

    final sentences = _splitSentences(cleaned);
    final result = <String>[];
    final buffer = StringBuffer();

    void flush() {
      final s = buffer.toString().trim();
      if (s.isNotEmpty) result.add(s);
      buffer.clear();
    }

    for (final sentence in sentences) {
      if (sentence.length > maxLength) {
        // 超长单句：先冲掉缓冲，再按上限硬切。
        flush();
        for (var i = 0; i < sentence.length; i += maxLength) {
          final end = (i + maxLength < sentence.length) ? i + maxLength : sentence.length;
          result.add(sentence.substring(i, end).trim());
        }
        continue;
      }
      if (buffer.length + sentence.length > maxLength) {
        flush();
      }
      buffer.write(sentence);
    }
    flush();
    return result;
  }

  /// 按中英文句末标点断句，标点跟随前句。
  static List<String> _splitSentences(String text) {
    final out = <String>[];
    final buf = StringBuffer();
    for (final ch in text.split('')) {
      buf.write(ch);
      if (_isBoundary(ch)) {
        out.add(buf.toString());
        buf.clear();
      }
    }
    final tail = buf.toString().trim();
    if (tail.isNotEmpty) out.add(tail);
    return out;
  }

  static bool _isBoundary(String ch) =>
      ch == '。' || ch == '！' || ch == '？' || ch == '.' || ch == '!' || ch == '?';
}
