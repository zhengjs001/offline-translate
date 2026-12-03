// 构造参数不能写成 `this._words`——Dart 禁止私有命名参数，只能手动赋值。
// ignore_for_file: prefer_initializing_formals

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart' show rootBundle;

import 'zh_g2p.dart';

/// 多语言音素化：构建期把「词/字形 → 音素」算好，端侧只做最长匹配 + 查表。
///
/// 为什么不移植规则：Espeak/misaki 的规则是 DSL + 上万条例外，逐条对齐必然走样；
/// 中文（[ZhG2p]）已经验证过「搬结果不搬规则」这条路——2MB 表换零依赖 + 零偏差。
///
/// 表由 `tool/tts/build_multi_g2p.py` 生成，落在 `assets/tts/g2p/<lang>.json`：
///
///     语言   覆盖手段
///     ----   ------------------------------------------------------------
///     en     17 万词（misaki gold 词典 + espeak 补常用词）
///     ja     7.9 万词 + 1.8 万单汉字读音 + 假名表
///     es/it/pt/fr  各 10 万常用词
///     hi     2.6 万词 + 487 条天城文音节（辅音 × 元音符 × virama）
///
/// 查不到时的兜底：按「最长可查前缀」切分重拼（`_lookupOrSplit`）。这比硬编码
/// 字母→音素规则简单得多，命中率也不差——人名地名往往能拆出可读音节。
class TtsG2p {
  TtsG2p._({
    required this.lang,
    required Map<String, String> words,
    required Map<String, String> chars,
    required Map<String, String> kana,
    required Map<String, String> akshara,
    required Map<String, String> punct,
    required List<String> digits,
    required int maxWord,
    required bool noSpace,
  })  : _words = words,
        _chars = chars,
        _kana = kana,
        _akshara = akshara,
        _punct = punct,
        _digits = digits,
        _maxWord = maxWord,
        _noSpace = noSpace;

  final String lang;

  /// 词 → 音素。键统一小写 + NFC（与构建脚本的 `norm()` 对齐）。
  final Map<String, String> _words;

  /// 仅日语：汉字码点 → 片假名读音。
  final Map<String, String> _chars;

  /// 仅日语：假名（平/片）→ 音素。
  final Map<String, String> _kana;

  /// 仅印地语：天城文音节 → 音素。
  final Map<String, String> _akshara;

  final Map<String, String> _punct;
  final List<String> _digits;
  final int _maxWord;

  /// 日语这类不写空格的语言，按下标最长匹配，不能按空白切词。
  final bool _noSpace;

  /// Kokoro 支持的语言（zh 走 [ZhG2p]，这里只管其余 7 种）。
  static const List<String> languages = ['en', 'ja', 'es', 'fr', 'it', 'pt', 'hi'];

  /// 每种语言的默认音色（都是女声，Kokoro 官方音色 ID）。
  static const Map<String, String> defaultVoice = {
    'zh': 'zf_xiaobei',
    'en': 'af_heart',
    'ja': 'jf_alpha',
    'es': 'ef_dora',
    'fr': 'ff_siwis',
    'it': 'if_sara',
    'pt': 'pf_dora',
    'hi': 'hf_alpha',
  };

  static final Map<String, TtsG2p> _cache = {};

  /// 加载（带缓存）。同一种语言只解析一次 JSON。
  static Future<TtsG2p> load(String lang) async {
    final cached = _cache[lang];
    if (cached != null) return cached;
    final raw = await rootBundle.loadString('assets/tts/g2p/$lang.json');
    final j = jsonDecode(raw) as Map<String, dynamic>;
    Map<String, String> strMap(String key) =>
        (j[key] as Map<String, dynamic>? ?? const {})
            .map((k, v) => MapEntry(k, v as String));
    final g = TtsG2p._(
      lang: lang,
      words: strMap('words'),
      chars: strMap('chars'),
      kana: strMap('kana'),
      akshara: strMap('akshara'),
      punct: strMap('punct'),
      digits: (j['digits'] as List?)?.cast<String>() ?? const [],
      maxWord: (j['maxWord'] as num?)?.toInt() ?? 16,
      noSpace: lang == 'ja',
    );
    _cache[lang] = g;
    return g;
  }

  /// 预加载某语言（失败不抛，交给真正调用时的兜底）。
  static Future<void> warmUp(String lang) async {
    if (lang == 'zh' || !languages.contains(lang)) return;
    try {
      await load(lang);
    } catch (_) {}
  }

  /// 把文本转成 Kokoro 的音素串。返回空串表示「这段没东西可读」。
  ///
  /// 标点会作为停顿标记保留在音素串里（Kokoro 靠它们断句），但**如果整段只有
  /// 标点**，返回空串——否则点播报会对着「，。」合成一段空白音频。
  String phonemize(String text) {
    final out = <String>[];
    var spoke = false;
    final s = text;
    var i = 0;
    while (i < s.length) {
      final ch = s[i];

      final pm = _punct[ch];
      if (pm != null) {
        if (pm.trim().isNotEmpty) out.add(pm.trim());
        i++;
        continue;
      }
      if (_isDigit(ch)) {
        final d = int.tryParse(ch);
        if (d != null && d < _digits.length) {
          final p = _words[_digits[d].toLowerCase()];
          if (p != null) {
            out.add(p);
            spoke = true;
          }
        }
        i++;
        continue;
      }
      if (ch.trim().isEmpty) {
        i++;
        continue;
      }

      if (_noSpace) {
        // 日语：从长到短在词表里找，找不到再退到假名 / 单汉字。
        var matched = false;
        for (var n = math.min(_maxWord, s.length - i); n >= 1; n--) {
          final p = _words[s.substring(i, i + n)];
          if (p != null) {
            out.add(p);
            i += n;
            matched = true;
            spoke = true;
            break;
          }
        }
        if (!matched) {
          final p = _charFallback(ch);
          if (p.isNotEmpty) {
            out.add(p);
            spoke = true;
          }
          i++;
        }
        continue;
      }

      // 有空格的语言：吃掉一个词，再查表 / 拆词。
      var j = i;
      while (j < s.length && _isWordChar(s[j])) {
        j++;
      }
      if (j == i) {
        i++; // 不认识的符号（emoji、特殊标点）：跳过，别让整句哑掉
        continue;
      }
      final p = _lookupOrSplit(s.substring(i, j).toLowerCase());
      if (p.isNotEmpty) {
        out.add(p);
        spoke = true;
      }
      i = j;
    }
    if (!spoke) return '';
    return out.where((e) => e.isNotEmpty).join(' ').trim();
  }

  /// 词表命中就直接用；否则按「最长可查前缀」切分重拼。
  ///
  /// 两级长度很关键：
  /// * 词表兜底从 2 个字起步 —— 单字母条目（'a' / 'e'）在表里很常见，
  ///   拿它去拆未知词只会拼出一堆噪音，宁可漏读也不算错；
  /// * 天城文/假名这类**一字即一音节**的表从 1 个字起步，否则「कखगघ」
  ///   永远匹配不上，整词哑掉。
  String _lookupOrSplit(String w) {
    final hit = _words[w];
    if (hit != null) return hit;
    final parts = <String>[];
    var i = 0;
    while (i < w.length) {
      var matched = false;
      for (var n = math.min(4, w.length - i); n >= 2; n--) {
        final p = _words[w.substring(i, i + n)];
        if (p != null) {
          parts.add(p);
          i += n;
          matched = true;
          break;
        }
      }
      if (!matched) {
        for (var n = math.min(3, w.length - i); n >= 1; n--) {
          final p = _akshara[w.substring(i, i + n)];
          if (p != null) {
            parts.add(p);
            i += n;
            matched = true;
            break;
          }
        }
      }
      if (!matched) i++;
    }
    return parts.join(' ');
  }

  /// 日语兜底：先假名直查，再汉字→片假名→音素。
  String _charFallback(String ch) {
    final kana = _kana[ch];
    if (kana != null) return kana;
    final cp = ch.codeUnitAt(0);
    final reading = _chars['$cp'];
    if (reading == null) return '';
    final buf = <String>[];
    for (var i = 0; i < reading.length; i++) {
      final p = _kana[reading[i]];
      if (p != null) buf.add(p);
    }
    return buf.join(' ');
  }

  static bool _isDigit(String c) {
    final u = c.codeUnitAt(0);
    return u >= 0x30 && u <= 0x39;
  }

  /// 词内字符：字母（含带音标的拉丁字母）+ 组合记号 + 天城文 + 假名/汉字。
  ///
  /// 用 `\p{L}` 的近似判断：Dart 正则支持 Unicode 属性，但逐字符调用太慢，
  /// 这里按码点区间筛，够用且快。
  static bool _isWordChar(String c) {
    final u = c.codeUnitAt(0);
    if (u < 0x80) {
      return (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) ||
          u == 0x27; // 撇号：don't / l'homme
    }
    // 拉丁扩展（é ñ ü ç ł ğ …）：西/法/葡/意几乎每个词都带，漏了就会把
    // 「mañana」切成「ma」+「ana」去查表，查出来的读音完全不对。
    if (u >= 0xA0 && u <= 0x24F) {
      // 排除 ×(0xD7) ÷(0xF7) 这两个数学符号
      return u != 0xD7 && u != 0xF7;
    }
    if (u >= 0x300 && u <= 0x36F) return true; // 组合音标
    if (u >= 0x380 && u <= 0x3FF) return true; // 希腊字母（少量借词）
    if (u >= 0x400 && u <= 0x4FF) return true; // 西里尔
    // 天城文。但 0x964/0x965（। ॥ 句号）夹在字母区中间，是标点不是音节，
    // 混进词里会让整词查不到、顺手把停顿也吃掉。
    if (u >= 0x900 && u <= 0x97F) return u != 0x964 && u != 0x965;
    if (u >= 0x3040 && u <= 0x30FF) return true; // 假名
    if (u >= 0x4E00 && u <= 0x9FFF) return true; // 汉字
    if (u >= 0xFF66 && u <= 0xFF9F) return true; // 半角片假名
    return false;
  }
}
