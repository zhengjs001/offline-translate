// ML Kit **文字识别（OCR）** 服务。
//
// 2026-12-10：同文件里的 `MlkitTranslatorEngine`（ML Kit Translate 翻译引擎）
// 已随方案 14 删除；翻译统一走 Qwen3-0.6B int4 整包。
// 这里保留的是拍照链路需要的 OCR —— 它不属于翻译引擎，不能一起删掉。
import 'dart:io';
import 'dart:math' show Point;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';

import 'translator_engine.dart';

/// 基于 ML Kit 的 OCR 实现（W7 拍照链路）。
///
/// ML Kit 按**文字系统**分了五个识别器，一个模型认不了所有语言：拉丁 / 中文
/// （含繁体与粤语）/ 日文 / 韩文 / 天城文（印地、马拉地、尼泊尔）。这里按源语种
/// 选对应识别器，识别为空时换一套兜底再试一次（源语言选错、中英混排都很常见，
/// 直接返回空会让用户以为自己拍歪了）。
///
/// 包围盒归一化为 0~1，供 [TranslationOverlay] 按原图比例叠加。
class MlkitOcrService implements OcrService {
  final Map<TextRecognitionScript, TextRecognizer> _recognizers = {};

  /// 语种码 → 脚本识别器。
  ///
  /// 五个脚本之外的语种（俄、阿、泰、希伯来…）统一回落拉丁：引擎没有它们的
  /// 模型，认出来是空，由上层「该语种不支持拍照」的提示拦住，不是靠这里兜。
  ///
  /// 注意上游枚举把天城文拼成了 `devanagiri`（少一个 a），Swift 侧却是
  /// `DevanagariTextRecognizerOptions`（拼写正确）。照官方拼写写这里编译不过。
  static TextRecognitionScript scriptForLang(String? lang) {
    final c = (lang ?? '').toLowerCase();
    // `yue` 粤语与 `zh-Hant` 繁体共用中文识别器（同一套汉字模型）。
    if (c.startsWith('zh') || c == 'yue') return TextRecognitionScript.chinese;
    if (c == 'ja') return TextRecognitionScript.japanese;
    if (c == 'ko') return TextRecognitionScript.korean;
    if (c == 'hi' || c == 'mr' || c == 'ne') {
      return TextRecognitionScript.devanagiri;
    }
    return TextRecognitionScript.latin;
  }

  /// 空结果时的第二套识别器。
  ///
  /// 只重试一次——每多跑一遍，拍照到出字的时间就翻倍。拉丁与中文互相救（中文页
  /// 拍英文招牌、英文页拍中英混排都是常见情况）；日/韩/天城字形差异太大，切了
  /// 也是空，只回落拉丁。
  static TextRecognitionScript fallbackFor(TextRecognitionScript s) =>
      s == TextRecognitionScript.latin
          ? TextRecognitionScript.chinese
          : TextRecognitionScript.latin;

  TextRecognizer _recognizerFor(TextRecognitionScript script) =>
      _recognizers[script] ??= TextRecognizer(script: script);

  @override
  Future<bool> isAvailable() async => true;

  /// 按 [lang] 选识别器识别；主识别器结果为空时换一套兜底重试一次。
  Future<OcrResult> recognizeWithScript(String imagePath, {String? lang}) async {
    final primary = scriptForLang(lang);
    final result = await _recognizeOnce(imagePath, primary);
    if (result.blocks.isNotEmpty) return result;

    final backup = fallbackFor(primary);
    if (backup == primary) return result;
    final retry = await _recognizeOnce(imagePath, backup);
    if (retry.blocks.isEmpty) return result;
    // 打出来是为了线上看源语言选错的比例，不额外提示用户（他已经拿到结果了）。
    debugPrint('[OCR] lang=$lang 主识别器 $primary 结果为空，改用 $backup 后成功');
    return retry;
  }

  /// 单次识别：指定脚本，一次 processImage。
  Future<OcrResult> _recognizeOnce(
    String imagePath,
    TextRecognitionScript script,
  ) async {
    final recognizer = _recognizerFor(script);
    final input = InputImage.fromFilePath(imagePath);

    // 取原图尺寸做归一化基准。
    double imgW = 0, imgH = 0;
    try {
      final bytes = await File(imagePath).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      imgW = frame.image.width.toDouble();
      imgH = frame.image.height.toDouble();
      frame.image.dispose();
      codec.dispose();
    } catch (_) {}

    final text = await recognizer.processImage(input);
    final w = imgW, h = imgH;
    final blocks = <OcrBlock>[];

    /// 一行（或没有行信息时的整段）→ 一个 OcrBlock。
    void push(String raw, ui.Rect rect, List<Point<int>> corners, List<String> langs) {
      final t = raw.replaceAll('\n', ' ').trim();
      if (t.isEmpty) return;
      final bw = w > 0 ? w : rect.right;
      final bh = h > 0 ? h : rect.bottom;
      if (bw <= 0 || bh <= 0) return;
      // ML Kit 的角点顺时针排列，P0→P1 就是文字走向；以前只取了 text+bbox，
      // 竖排/旋转照片的译文才会被横着写回去。这里把方向信息接回来。
      var angle = 0;
      if (corners.length >= 2) {
        final p0 = corners[0];
        final p1 = corners[1];
        angle = quarterTurnFromVector(p1.x - p0.x, p1.y - p0.y) * 90;
      }
      blocks.add(OcrBlock(
        text: t,
        left: (rect.left / bw).clamp(0.0, 1.0),
        top: (rect.top / bh).clamp(0.0, 1.0),
        width: (rect.width / bw).clamp(0.0, 1.0),
        height: (rect.height / bh).clamp(0.0, 1.0),
        angle: angle,
        rtl: languagesAreRtl(langs),
      ));
    }

    for (final b in text.blocks) {
      // 按**行**成块，不按段。ML Kit 会把间距近的相邻行归进同一段（奖牌上的
      // 「标题 + 副标题」就是一段），整段翻译会把两行拼成一句话、再塞进跨两行
      // 的框：译文语义崩、字号被压成蚂蚁、位置还掉进两行之间的空档。
      if (b.lines.isEmpty) {
        push(b.text, b.boundingBox, b.cornerPoints, b.recognizedLanguages);
        continue;
      }
      for (final line in b.lines) {
        push(line.text, line.boundingBox, line.cornerPoints, line.recognizedLanguages);
      }
    }
    return OcrResult(fullText: text.text.trim(), blocks: blocks);
  }

  @override
  Future<OcrResult> recognize(String imagePath, {String? lang}) =>
      recognizeWithScript(imagePath, lang: lang);

  /// 内存图片：ML Kit 只接受文件路径，先落临时文件再走同一条链路，用完即删。
  @override
  Future<OcrResult> recognizeBytes(List<int> bytes, {String? lang}) async {
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/ocr_${DateTime.now().microsecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(bytes, flush: true);
    try {
      return await recognizeWithScript(file.path, lang: lang);
    } finally {
      // Windows / 部分 Android 上句柄释放有延迟，删除失败不影响结果。
      for (var i = 0; i < 3; i++) {
        try {
          if (await file.exists()) await file.delete();
          break;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
    }
  }

  /// 关掉所有已创建的识别器。
  ///
  /// 稳态最多两个（主 + 兜底），但用户可能在一次会话里换过多种源语言，
  /// 所以按 map 全关，不能只关拉丁与中文。
  @override
  Future<void> dispose() async {
    for (final r in _recognizers.values) {
      try {
        await r.close();
      } catch (_) {}
    }
    _recognizers.clear();
  }
}
