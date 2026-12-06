import '../core/text_utils.dart';
import '../engine/translator_engine.dart';
import 'shot_layout.dart';

/// 管线 A 编排结果：原文 / 译文 / 失败原因。
class PipelineAResult {
  final String source;
  final String? translation;
  final TranslateFailure? failure;

  /// 缺模型时缺的是哪个语种（透传自 [TranslateResult.missingLang]）。
  final String? missingLang;

  /// 分片数（用于历史 meta「N 句」）。
  final int chunkCount;

  const PipelineAResult({
    required this.source,
    required this.translation,
    required this.failure,
    this.missingLang,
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
          missingLang: r.missingLang,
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
  /// 逐块叠加走 [translateShotBlocks]（W11）。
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
      missingLang: r.missingLang,
      blockCount: blocks.length,
    );
  }

  /// 拍照链路（逐块，W11）：每块原文 → 译文，并带上归一化包围盒供叠加定位。
  ///
  /// 块数由 [ShotLayout.pickBlocks] 限制（默认最多 6 块）：原图上文本块动辄
  /// 十几二十个，全铺开既看不清也拖慢渲染。某块翻译失败时该块 `mt` 为 null，
  /// 调用方只画原文，不影响其它块。
  Future<List<ShotBlock>> translateShotBlocks(
    OcrResult ocr, {
    required String sourceLang,
    required String targetLang,
    int maxBlocks = 6,
  }) async {
    final picked = ShotLayout.pickBlocks(ocr.blocks, max: maxBlocks);
    if (picked.isEmpty) return const [];

    final texts = [for (final b in picked) TextUtils.clean(b.text)];
    final mts = <String?>[];
    for (final t in texts) {
      if (t.isEmpty) {
        mts.add(null);
        continue;
      }
      final r = await engine.translate(t, sourceLang: sourceLang, targetLang: targetLang);
      mts.add(r.isOk ? r.text!.trim() : null);
    }

    return [
      for (var i = 0; i < picked.length; i++)
        ShotBlock(
          src: texts[i],
          mt: mts[i],
          left: picked[i].left,
          top: picked[i].top,
          width: picked[i].width,
          height: picked[i].height,
          angle: picked[i].angle,
          rtl: picked[i].rtl,
        ),
    ];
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

  /// 缺模型时缺的是哪个语种（透传自 [TranslateResult.missingLang]）。
  final String? missingLang;
  final int blockCount;

  const ShotResult({
    required this.src,
    required this.mt,
    required this.failure,
    this.missingLang,
    required this.blockCount,
  });

  bool get isOk => mt != null;
}

/// 逐块结果：原文 / 译文（可能为 null）+ 归一化包围盒（相对原图 0~1）。
class ShotBlock {
  final String src;
  final String? mt;
  final double left, top, width, height;

  /// 原文走向（0/90/180/270）与 RTL 标记，决定译文怎么贴回去。
  final int angle;
  final bool rtl;

  const ShotBlock({
    required this.src,
    required this.mt,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.angle = 0,
    this.rtl = false,
  });
}
