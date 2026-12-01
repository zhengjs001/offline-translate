import '../core/text_utils.dart';
import '../engine/translator_engine.dart';

/// 管线 A 编排结果：原文 / 译文 / 失败原因。
class PipelineAResult {
  final String source;
  final String? translation;
  final TranslateFailure? failure;
  /// 分片数（用于历史 meta「N 句」）。
  final int chunkCount;

  const PipelineAResult({
    required this.source,
    required this.translation,
    required this.failure,
    required this.chunkCount,
  });

  bool get isOk => translation != null;
}

/// 管线 A：文本 / OCR → 清洗分片 → MT → 拼接（03 §8.1）。
///
/// 只依赖 [TranslatorEngine] 抽象，可注入 fake 单测；
/// 引擎选择（ML Kit / 未来开源备选）不在本类硬编码。
class PipelineA {
  final TranslatorEngine engine;

  PipelineA(this.engine);

  /// 单段最大字符数；超出按句切分，分片结果按原顺序拼接。
  static const int maxChunkLength = 500;

  /// 翻译一段文本。
  Future<PipelineAResult> translateText(
    String input, {
    required String sourceLang,
    required String targetLang,
  }) async {
    final cleaned = TextUtils.clean(input);
    if (cleaned.isEmpty) {
      return const PipelineAResult(
        source: '',
        translation: null,
        failure: TranslateFailure.badInput,
        chunkCount: 0,
      );
    }

    final chunks = TextUtils.chunk(cleaned, maxLength: maxChunkLength);
    final out = <String>[];
    for (final chunk in chunks) {
      final r = await engine.translate(chunk, sourceLang: sourceLang, targetLang: targetLang);
      if (!r.isOk) {
        return PipelineAResult(
          source: cleaned,
          translation: null,
          failure: r.failure,
          chunkCount: chunks.length,
        );
      }
      out.add(r.text!.trim());
    }

    // 分片按原顺序用空格拼接；中文之间不加空格更自然，统一交给调用方展示。
    return PipelineAResult(
      source: cleaned,
      translation: _join(out, targetLang),
      failure: null,
      chunkCount: chunks.length,
    );
  }

  /// 翻译 OCR 结果中的每个文本块（拍照链路），返回与块对齐的译文。
  Future<List<String?>> translateBlocks(
    List<String> blockTexts, {
    required String sourceLang,
    required String targetLang,
  }) async {
    final result = <String?>[];
    for (final t in blockTexts) {
      final cleaned = TextUtils.clean(t);
      if (cleaned.isEmpty) {
        result.add(null);
        continue;
      }
      final r = await engine.translate(cleaned, sourceLang: sourceLang, targetLang: targetLang);
      result.add(r.isOk ? r.text!.trim() : null);
    }
    return result;
  }

  /// 拍照链路：从 OCR 结果取主导文本块翻译，返回胶囊所需的原文 / 译文。
  ///
  /// 原型 s-camera 只有上下两个胶囊位（.over-pill），因此这里取「首个非空块」
  /// 作为展示文本，而不是把每个块按坐标铺开——与高保真原型保持 1:1。
  Future<ShotResult> translateShot(
    OcrResult ocr, {
    required String sourceLang,
    required String targetLang,
  }) async {
    final blocks = ocr.blocks.where((b) => b.text.trim().isNotEmpty).toList();
    final raw = blocks.isNotEmpty ? blocks.first.text : ocr.fullText;
    final src = TextUtils.clean(raw);
    if (src.isEmpty) {
      return const ShotResult(
        src: '',
        mt: null,
        failure: TranslateFailure.badInput,
        blockCount: 0,
      );
    }
    final r = await engine.translate(src, sourceLang: sourceLang, targetLang: targetLang);
    return ShotResult(
      src: src,
      mt: r.isOk ? r.text!.trim() : null,
      failure: r.failure,
      blockCount: blocks.length,
    );
  }

  /// 中文 / 日文目标语不加空格拼接；其他语种加空格。
  String _join(List<String> parts, String targetLang) {
    final cjk = targetLang.startsWith('zh') || targetLang == 'ja';
    return parts.join(cjk ? '' : ' ');
  }
}

/// 拍照链路单次结果：主导原文 + 译文 + 块数（供胶囊展示与历史 meta）。
class ShotResult {
  final String src;
  final String? mt;
  final TranslateFailure? failure;
  final int blockCount;

  const ShotResult({
    required this.src,
    required this.mt,
    required this.failure,
    required this.blockCount,
  });

  bool get isOk => mt != null;
}
