import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/domain/pipeline_a.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// 可控 fake 引擎：按预设映射返回译文，或指定失败。
class _FakeEngine implements TranslatorEngine {
  final Map<String, String> dict;
  final TranslateFailure? failWith;
  final List<String> calls = [];

  _FakeEngine({this.dict = const {}, this.failWith});

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> isModelDownloaded(String targetLang) async => true;

  @override
  Future<ModelDownloadOutcome> downloadModel(
    String targetLang, {
    bool force = false,
  }) async =>
      ModelDownloadOutcome.success;

  @override
  Future<TranslateResult> translate(String text, {required String sourceLang, required String targetLang}) async {
    calls.add(text);
    if (failWith != null) return TranslateResult.fail(failWith);
    return TranslateResult.ok(dict[text] ?? '[$text]');
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  test('正常翻译：清洗空白后返回译文，chunkCount=1', () async {
    final engine = _FakeEngine(dict: {'你好世界': 'Hello world'});
    final r = await PipelineA(engine).translateText(
      '  你好世界 \n\n ',
      sourceLang: 'zh',
      targetLang: 'en',
    );
    expect(r.isOk, isTrue);
    expect(r.translation, 'Hello world');
    expect(r.chunkCount, 1);
    expect(engine.calls.single, '你好世界', reason: '应先清洗再送翻译');
  });

  test('空输入：badInput，不调用引擎', () async {
    final engine = _FakeEngine();
    final r = await PipelineA(engine).translateText('   ', sourceLang: 'zh', targetLang: 'en');
    expect(r.isOk, isFalse);
    expect(r.failure, TranslateFailure.badInput);
    expect(engine.calls, isEmpty);
  });

  test('失败透传：引擎返回 langUnsupported 时原样上抛', () async {
    final engine = _FakeEngine(failWith: TranslateFailure.langUnsupported);
    final r = await PipelineA(engine).translateText('hello', sourceLang: 'zh', targetLang: 'xx');
    expect(r.isOk, isFalse);
    expect(r.failure, TranslateFailure.langUnsupported);
  });

  test('超长文本：按句分片、逐片翻译、按顺序拼接', () async {
    // 构造 3 句、每句 200 字，总长 600 > 500，应切成多片。
    final s1 = '${'甲' * 199}。';
    final s2 = '${'乙' * 199}。';
    final s3 = '${'丙' * 199}。';
    final engine = _FakeEngine();
    final r = await PipelineA(engine).translateText('$s1$s2$s3', sourceLang: 'zh', targetLang: 'en');
    expect(r.isOk, isTrue);
    expect(r.chunkCount, greaterThan(1), reason: '超长文本应被分片');
    expect(engine.calls.length, r.chunkCount);
    // 英文目标语以空格拼接。
    expect(r.translation, contains(' '));
  });

  test('中文目标语：分片以空串拼接（不加空格）', () async {
    final s1 = '${'a' * 400}.';
    final s2 = '${'b' * 400}.';
    final engine = _FakeEngine();
    final r = await PipelineA(engine).translateText('$s1 $s2', sourceLang: 'en', targetLang: 'zh');
    expect(r.isOk, isTrue);
    expect(r.translation, isNot(contains('] [')));
  });

  test('拍照逐块翻译：空块跳过返回 null，其余按块对齐', () async {
    final engine = _FakeEngine(dict: {'No Smoking': '禁止吸烟'});
    final out = await PipelineA(engine).translateBlocks(
      ['No Smoking', '   ', 'Exit'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(out.length, 3);
    expect(out[0], '禁止吸烟');
    expect(out[1], isNull, reason: '空块不送翻译');
    expect(out[2], '[Exit]');
  });

  group('拍照单次结果 translateShot', () {
    OcrResult ocrOf(List<String> texts) => OcrResult(
          fullText: texts.join('\n'),
          blocks: [
            for (final t in texts)
              OcrBlock(text: t, left: 0.1, top: 0.2, width: 0.5, height: 0.1),
          ],
        );

    test('取首个非空块作为展示原文，并返回其译文与块数', () async {
      final engine = _FakeEngine(dict: {'No Smoking': '禁止吸烟'});
      final r = await PipelineA(engine).translateShot(
        ocrOf(['  ', 'No Smoking', 'Exit']),
        sourceLang: 'en',
        targetLang: 'zh',
      );
      expect(r.isOk, isTrue);
      expect(r.src, 'No Smoking', reason: '跳过空块，取首个有效块');
      expect(r.mt, '禁止吸烟');
      expect(r.blockCount, 2, reason: '块数只统计有效块，用于历史 meta「N 句」');
      expect(engine.calls.single, 'No Smoking', reason: '只翻译主导块，不逐块刷屏');
    });

    test('OCR 全空：badInput，不调用引擎', () async {
      final engine = _FakeEngine();
      final r = await PipelineA(engine).translateShot(
        ocrOf(['   ', '\n']),
        sourceLang: 'en',
        targetLang: 'zh',
      );
      expect(r.isOk, isFalse);
      expect(r.failure, TranslateFailure.badInput);
      expect(r.src, '');
      expect(engine.calls, isEmpty);
    });

    test('引擎失败：failure 透传且 mt 为空（UI 回退原型文案）', () async {
      final engine = _FakeEngine(failWith: TranslateFailure.engineUnavailable);
      final r = await PipelineA(engine).translateShot(
        ocrOf(['No Smoking']),
        sourceLang: 'en',
        targetLang: 'zh',
      );
      expect(r.isOk, isFalse);
      expect(r.mt, isNull);
      expect(r.failure, TranslateFailure.engineUnavailable);
      expect(r.src, 'No Smoking', reason: '原文仍可用于展示');
    });
  });
}
