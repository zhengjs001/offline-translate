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

  /// 裁掉 [next] 开头与 [prev] 结尾重复的部分。
  ///
  /// 用在哪：VAD 把一个长句切开时，两段之间留了 [overlapMs] 的重叠音频，切点上
  /// 那个字会被识别两遍 —— 上一句的结尾和下一句的开头各出现一次，界面就成了
  /// 「我们明天明天上午开会」。这里按「上一句的后缀 == 本句的前缀」把重复的一半
  /// 去掉。
  ///
  /// 只在 2~[maxLen] 个字符之间找，且必须整段相等：宁可留一处重复，也不能把
  /// 正常的「谢谢谢谢」这种口语裁坏。
  static String stripRepeatedPrefix(String prev, String next, {int maxLen = 8}) {
    if (prev.isEmpty || next.isEmpty) return next;
    final a = _normalizeForOverlap(prev);
    final b = _normalizeForOverlap(next);
    if (a.isEmpty || b.isEmpty) return next;

    var best = 0;
    for (var n = maxLen; n >= 2; n--) {
      if (a.length < n || b.length < n) continue;
      if (a.substring(a.length - n) == b.substring(0, n)) {
        best = n;
        break;
      }
    }
    if (best == 0) return next;

    // 归一化后的字符数 ≠ 原串字符数（标点/空格被跳过），所以按原串重新数一遍。
    var count = 0;
    for (var i = 0; i < next.length; i++) {
      if (!_isOverlapSpace(next[i])) count++;
      if (count == best) {
        // 切点后面常跟着一个逗号（「开会，记得带电脑」→「，记得带电脑」），
        // 一起吃掉，否则上屏会以标点开头。
        var j = i + 1;
        while (j < next.length &&
            (_isOverlapSpace(next[j]) || _isPunct(next[j]))) {
          j++;
        }
        return next.substring(j);
      }
    }
    return next;
  }

  /// 比对用的归一化：去掉空白、标点、大小写差异，只留字。
  static String _normalizeForOverlap(String s) {
    final buf = StringBuffer();
    for (final ch in s.toLowerCase().split('')) {
      if (_isOverlapSpace(ch) || _isPunct(ch)) continue;
      buf.write(ch);
    }
    return buf.toString();
  }

  static bool _isOverlapSpace(String ch) =>
      ch == ' ' || ch == '\n' || ch == '\t' || ch == '\u3000';

  static bool _isPunct(String ch) {
    const punct = '，。！？、；：,.!?;:""\'\'（）()《》<>—…·';
    return punct.contains(ch);
  }
}
