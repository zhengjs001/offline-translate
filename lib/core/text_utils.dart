/// 文本清洗与分片（03 §8.1 管线 A 的第一个节点）。
class TextUtils {
  /// 去换行、多余空格、首尾空白；不改动原文语义。
  static String clean(String input) {
    return input.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// 按最大长度分片，优先在句末标点处切分；一期桩，供管线 A 透传。
  static List<String> chunk(String input, {int maxLength = 500}) {
    final cleaned = clean(input);
    if (cleaned.isEmpty) return const [];
    final result = <String>[];
    final buffer = StringBuffer();
    for (final ch in cleaned.split('')) {
      buffer.write(ch);
      if (buffer.length >= maxLength && _isBoundary(ch)) {
        result.add(buffer.toString().trim());
        buffer.clear();
      }
    }
    final tail = buffer.toString().trim();
    if (tail.isNotEmpty) result.add(tail);
    return result;
  }

  static bool _isBoundary(String ch) =>
      ch == '。' || ch == '！' || ch == '？' || ch == '.' || ch == '!' || ch == '?';
}
