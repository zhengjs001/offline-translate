import 'dart:convert';

import 'package:flutter/services.dart';

/// 中文音素化：汉字 → 拼音（tone3）→ IPA。
///
/// 规则全部在构建期跑完（见 `tool/tts/build_zh_g2p.py`），运行时只做查表：
/// - `chars`：汉字码点 → `ni3` / `ni3,ne5`（首个为默认读法）
/// - `words`：词 → 逐字 tone3，用来处理多音字（「银行」是 `yin2,hang2`）
/// - `syll`：tone3 拼音 → IPA 音素串（含声调箭头 ↓↗↘→）
///
/// 为什么不搬 misaki 的声母/韵母切分规则：那层依赖 pypinyin 的 strict 细节，
/// 逐条对齐容易漏，而它本身只是个纯函数——直接固化结果更可靠。
class ZhG2p {
  final Map<String, String> _chars;
  final Map<String, String> _words;
  final Map<String, String> _syll;
  final Map<String, String> _punct;
  final int _maxWord;

  ZhG2p._(this._chars, this._words, this._syll, this._punct, this._maxWord);

  static ZhG2p? _cached;

  /// 首次调用会解析约 2MB JSON，之后复用。
  static Future<ZhG2p> load({AssetBundle? bundle}) async {
    if (_cached != null) return _cached!;
    final raw = await (bundle ?? rootBundle).loadString('assets/tts/zh_g2p.json');
    final m = jsonDecode(raw) as Map<String, dynamic>;
    Map<String, String> cast(Object? o) =>
        (o as Map).map((k, v) => MapEntry(k as String, v as String));
    _cached = ZhG2p._(
      cast(m['chars']),
      cast(m['words']),
      cast(m['syll']),
      cast(m['punct']),
      m['maxWord'] as int,
    );
    return _cached!;
  }

  /// 文本 → IPA。中文逐字转音素后**不加空格**——端侧没有分词器，
  /// 逐字插空格会让每个音节都变成停顿；标点处的空格已经由 `_normalize` 给出。
  /// 英文直接丢弃（Kokoro 中文音色不带英文音素表，混读会更糟）。
  String phonemize(String text) {
    final normalized = _normalize(text);
    final out = StringBuffer();
    var i = 0;
    void emit(String syls) {
      for (final s in syls.split(',')) {
        final p = _syll[s];
        if (p != null) out.write(p);
      }
    }

    while (i < normalized.length) {
      // 1) 词级最长匹配（多音字靠这个）
      var hit = false;
      final maxLen = (normalized.length - i) < _maxWord ? normalized.length - i : _maxWord;
      for (var len = maxLen; len >= 2; len--) {
        final w = normalized.substring(i, i + len);
        final syl = _words[w];
        if (syl != null) {
          emit(syl);
          i += len;
          hit = true;
          break;
        }
      }
      if (hit) continue;

      // 2) 单字（汉字都在 BMP 内，按 code unit 取即可）
      final cu = normalized.codeUnitAt(i);
      final syl = _chars['$cu'];
      if (syl != null) {
        emit(syl);
        i++;
        continue;
      }

      // 3) 空格与标点：保留在音素串里，Kokoro 会把它们当作停顿
      final ch = String.fromCharCode(cu);
      if (ch == ' ' || _keepPunct.contains(ch)) {
        out.write(ch);
      }
      i++;
    }
    return out.toString().replaceAll('\u032f', '').trim();
  }

  static const _keepPunct = ',.;:!?—…“”()';

  /// 标点归一 + 阿拉伯数字转中文（对齐 PC 端 `cn2an.transform(text, 'an2cn')`：
  /// 2026 → 二千零二十六）。
  String _normalize(String text) {
    final buf = StringBuffer();
    final digits = StringBuffer();

    void flush() {
      if (digits.isEmpty) return;
      buf.write(_intToZh(int.parse(digits.toString())));
      digits.clear();
    }

    for (final ch in text.split('')) {
      final c = ch.codeUnitAt(0);
      if (c >= 0x30 && c <= 0x39) {
        if (digits.length < 12) digits.write(ch);
        continue;
      }
      flush();
      buf.write(_punct[ch] ?? ch);
    }
    flush();
    return buf.toString();
  }

  static const _d = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
  static const _unit = ['', '十', '百', '千'];

  String _intToZh(int n) {
    if (n == 0) return '零';
    if (n >= 100000000) {
      final hi = _intToZh(n ~/ 100000000);
      final lo = _group(n % 100000000);
      return lo.isEmpty ? '$hi亿' : '$hi亿$lo';
    }
    if (n >= 10000) {
      final hi = _group(n ~/ 10000);
      final lo = _group(n % 10000);
      return lo.isEmpty ? '$hi万' : '$hi万$lo';
    }
    return _group(n);
  }

  /// 处理 0..9999 一段：连续零合并成一个「零」，但万/亿接缝处要补零（如 100000001）。
  String _group(int n) {
    if (n == 0) return '';
    final s = n.toString();
    final buf = StringBuffer();
    var zero = false;
    for (var i = 0; i < s.length; i++) {
      final digit = s.codeUnitAt(i) - 0x30;
      final pos = s.length - 1 - i;
      if (digit == 0) {
        zero = true;
        continue;
      }
      if (zero && buf.isNotEmpty) buf.write('零');
      zero = false;
      buf.write(_d[digit]);
      buf.write(_unit[pos]);
    }
    final r = buf.toString();
    return r.startsWith('一十') ? r.substring(1) : r;
  }
}
