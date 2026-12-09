import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/mt/qwen_tokenizer.dart';

/// MT 分词器与 HF Tokenizers 的逐 token 对照。
///
/// **需要真实词表**：`tokenizer.json` 有 11 MB，不进仓库。跑之前把资源包里的
/// 文件放到下面任一路径（或设环境变量 `QWEN_TOKENIZER`）：
///
/// ```bash
/// QWEN_TOKENIZER=/tmp/mtmodel/tokenizer.json flutter test test/qwen_tokenizer_test.dart
/// ```
///
/// 找不到文件时整组跳过 —— 分词器代码本身仍被 `flutter analyze` 与其它单测覆盖，
/// 但「编码结果是否与官方一致」只有在有词表时才能验。
///
/// 期望值（`test/fixtures_qwen_tok.json`）由官方 `tokenizers` 库生成：
/// `Tokenizer.from_file(...).encode(text, add_special_tokens=False).ids`。
void main() {
  final tokenizerPath = Platform.environment['QWEN_TOKENIZER'] ?? '/tmp/mtmodel/tokenizer.json';
  final hasTokenizer = File(tokenizerPath).existsSync();
  final fixturesPath = 'test/fixtures_qwen_tok.json';
  final hasFixtures = File(fixturesPath).existsSync();

  group('QwenTokenizer（需真实词表）', () {
    late QwenTokenizer tok;
    late List<dynamic> fixtures;

    setUpAll(() {
      tok = QwenTokenizer.parse(File(tokenizerPath).readAsStringSync());
      fixtures = jsonDecode(File(fixturesPath).readAsStringSync()) as List<dynamic>;
    });

    test('词表规模与官方一致', () {
      // tokenizer.json 的 model.vocab 是 151643 条（含 26 个 added token 中的
      // 一部分），少一条就说明扫描器在某个转义上提前退出了。
      expect(tok.vocabSize, 151643);
    });

    test('编码结果与 HF Tokenizers 逐 token 相同', () {
      for (final f in fixtures) {
        final map = f as Map<String, dynamic>;
        final text = map['text'] as String;
        final want = (map['ids'] as List).cast<int>();
        expect(tok.encode(text), want, reason: '编码不一致：${jsonEncode(text)}');
      }
    });

    test('解码可逆', () {
      for (final f in fixtures) {
        final map = f as Map<String, dynamic>;
        final text = map['text'] as String;
        expect(tok.decode(tok.encode(text)), text, reason: '解码不一致：${jsonEncode(text)}');
      }
    });

    test('空串与纯空白', () {
      expect(tok.encode(''), isEmpty);
      expect(tok.decode(const []), '');
      expect(tok.decode(tok.encode('   ')), '   ');
    });

    // 反证：早期版本只扫 `vocab` + `merges`，`<|im_start|>` 被切成
    // `<`、`|`、`im`、`_start`… 模型读到字面量标记后开始续写 prompt，
    // 真机上表现为「译文变成一段自问自答 + 几十个 </thinks>」。
    test('added_tokens 必须被当成原子 token', () {
      expect(tok.addedCount, 26);
      expect(tok.encode('<|endoftext|>'), [151643]);
      expect(tok.encode('<|im_start|>'), [151644]);
      expect(tok.encode('<|im_end|>'), [151645]);
      // 预填的空思考块：`<think>` + 空白 + `</think>` + 空白 → 4 个 token。
      final pre = tok.encode('<think>\n\n</think>\n\n');
      expect(pre.length, 4, reason: '实际 $pre');
      expect(pre[0], 151667);
      expect(pre[2], 151668);
    });

    test('混排时特殊 token 两侧仍按各自段落编码', () {
      final mixed = tok.encode('<|im_start|>user\nhi<|im_end|>\n');
      expect(mixed.first, 151644);
      expect(mixed.contains(151645), isTrue);
      // 特殊 token 之间那段普通文本，与单独编码它自己应当一致
      expect(mixed.sublist(1, 1 + tok.encode('user\nhi').length), tok.encode('user\nhi'));
    });
  }, skip: (!hasTokenizer || !hasFixtures)
      ? '缺少 tokenizer.json（设 QWEN_TOKENIZER 指向资源包里的文件）或 fixture'
      : null);
}
