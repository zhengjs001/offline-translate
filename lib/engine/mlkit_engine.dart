import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:google_mlkit_translation/google_mlkit_translation.dart';
import 'package:path_provider/path_provider.dart';

import 'translator_engine.dart';

/// 应用语种码 → ML Kit 翻译语种（BCP-47）。
/// 返回 null 表示该语种不在 ML Kit 支持清单内（03 §8.1：引导下载 Qwen 整包或提示不支持离线）。
TranslateLanguage? mlkitLanguageOf(String code) {
  final c = code.toLowerCase();
  final normalized = switch (c) {
    'zh-cn' || 'zh-hans' || 'zh-tw' || 'zh-hant' || 'zh-hk' => 'zh',
    'pt-br' => 'pt',
    'fil' => 'tl',
    _ => c.split('-').first,
  };
  for (final lang in TranslateLanguage.values) {
    if (lang.bcpCode == normalized) return lang;
  }
  return null;
}

/// 基于 Google ML Kit 的离线翻译实现（W7 管线 A）。
///
/// - 懒加载：首次 translate 才创建 [OnDeviceTranslator]。
/// - 语种切换即释放旧实例，避免多 Translator 常驻。
/// - 无 GMS / 通道不可用 → [TranslateFailure.engineUnavailable]，由 UI 提示暂不支持离线。
class MlkitTranslatorEngine implements TranslatorEngine {
  OnDeviceTranslator? _translator;
  String? _pairKey;
  bool? _available;

  /// 原生系统能力通道（见 android/.../MainActivity.kt）。
  static const _system = MethodChannel('yileme/system');

  /// 是否装了 GMS（三态：true / false / null=通道不可用）。
  ///
  /// 这一层不能省：ML Kit 的 ModelManager 在无 GMS 机型上**不抛异常**，
  /// `isModelDownloaded` 只返回 false，Dart 侧无法据此判定引擎不可用；
  /// 真等到 translateText 才挂死，只能落到超时分支，提示成「设备性能不足」。
  Future<bool?> _probeGms() async {
    try {
      return await _system
          .invokeMethod<bool>('hasGms')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// 可用性探测：先看 GMS，再看 ModelManager 是否能正常应答。
  ///
  /// 加超时兜底：个别 ROM 上通道可能长时间无响应，此时按不可用处理，
  /// 避免「翻译中…」永久卡住（按钮状态依赖本方法返回）。
  @override
  Future<bool> isAvailable() async {
    if (_available != null) return _available!;
    if (await _probeGms() == false) {
      _available = false;
      return false;
    }
    try {
      final manager = OnDeviceTranslatorModelManager();
      // 任意一次探测调用；无 GMS 时抛 PlatformException / MissingPluginException。
      await manager
          .isModelDownloaded(TranslateLanguage.english.bcpCode)
          .timeout(const Duration(seconds: 5));
      _available = true;
    } catch (_) {
      _available = false;
    }
    return _available!;
  }

  @override
  Future<bool> isModelDownloaded(String targetLang) async {
    final lang = mlkitLanguageOf(targetLang);
    if (lang == null) return false;
    try {
      final manager = OnDeviceTranslatorModelManager();
      return await manager.isModelDownloaded(lang.bcpCode);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> downloadModel(String targetLang) async {
    final lang = mlkitLanguageOf(targetLang);
    if (lang == null) return false;
    // 无 GMS 时 downloadModel 同样**不抛异常**，直接返回 true 假装成功
    // （与 isModelDownloaded 只返 false 是同一个坑）。不加这道判断，UI 会把
    // 语种标成「已下载」，用户之后每次翻译还是失败，且无从恢复。
    if (!await isAvailable()) return false;
    try {
      final manager = OnDeviceTranslatorModelManager();
      // 决策：不强制 Wi-Fi（原型允许蜂窝下载），失败由调用方提示。
      return await manager.downloadModel(lang.bcpCode, isWifiRequired: false);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<TranslateResult> translate(
    String text, {
    required String sourceLang,
    required String targetLang,
  }) async {
    if (text.trim().isEmpty) return const TranslateResult.fail(TranslateFailure.badInput);

    final src = mlkitLanguageOf(sourceLang);
    final tgt = mlkitLanguageOf(targetLang);
    if (src == null || tgt == null) {
      return const TranslateResult.fail(TranslateFailure.langUnsupported);
    }
    if (!await isAvailable()) {
      return const TranslateResult.fail(TranslateFailure.engineUnavailable);
    }
    // 模型没下就直说：不开这道检查，ML Kit 会挂在那里等在线下载，
    // 12 秒后落进 timeout 分支提示「设备性能不足」，把网络问题说成性能问题。
    if (!await isModelDownloaded(sourceLang) || !await isModelDownloaded(targetLang)) {
      return const TranslateResult.fail(TranslateFailure.modelMissing);
    }

    try {
      final key = '${src.bcpCode}->${tgt.bcpCode}';
      if (_translator == null || _pairKey != key) {
        await _translator?.close();
        _translator = OnDeviceTranslator(sourceLanguage: src, targetLanguage: tgt);
        _pairKey = key;
      }
      final out = await _translator!
          .translateText(text)
          .timeout(const Duration(seconds: 12));
      return TranslateResult.ok(out);
    } on TimeoutException {
      return const TranslateResult.fail(TranslateFailure.timeout);
    } catch (e) {
      // 模型未下载时 ML Kit 抛错，归为语种不支持以便 UI 引导下载。
      final msg = e.toString().toLowerCase();
      if (msg.contains('model') && msg.contains('not')) {
        return const TranslateResult.fail(TranslateFailure.langUnsupported);
      }
      return const TranslateResult.fail(TranslateFailure.unknown);
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await _translator?.close();
    } catch (_) {}
    _translator = null;
    _pairKey = null;
  }
}

/// 基于 ML Kit 的 OCR 实现（W7 拍照链路）。
///
/// 中文 / 日文 / 韩文用 [TextRecognitionScript.chinese]，其余用 latin。
/// 包围盒归一化为 0~1，供 [TranslationOverlay] 按原图比例叠加。
class MlkitOcrService implements OcrService {
  TextRecognizer? _latin;
  TextRecognizer? _cjk;

  TextRecognizer _recognizerFor(String script) {
    if (script == 'cjk') {
      return _cjk ??= TextRecognizer(script: TextRecognitionScript.chinese);
    }
    return _latin ??= TextRecognizer(script: TextRecognitionScript.latin);
  }

  @override
  Future<bool> isAvailable() async => true;

  /// [script] 传 'cjk' 走中文识别器；默认 latin（中英混排也能识别大部分拉丁字符）。
  Future<OcrResult> recognizeWithScript(String imagePath, {String script = 'cjk'}) async {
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
    final blocks = <OcrBlock>[];
    for (final b in text.blocks) {
      final rect = b.boundingBox;
      final w = imgW > 0 ? imgW : rect.right;
      final h = imgH > 0 ? imgH : rect.bottom;
      if (w <= 0 || h <= 0) continue;
      blocks.add(OcrBlock(
        text: b.text.replaceAll('\n', ' ').trim(),
        left: (rect.left / w).clamp(0.0, 1.0),
        top: (rect.top / h).clamp(0.0, 1.0),
        width: (rect.width / w).clamp(0.0, 1.0),
        height: (rect.height / h).clamp(0.0, 1.0),
      ));
    }
    return OcrResult(fullText: text.text.trim(), blocks: blocks);
  }

  @override
  Future<OcrResult> recognize(String imagePath) => recognizeWithScript(imagePath);

  /// 内存图片：ML Kit 只接受文件路径，先落临时文件再走同一条链路，用完即删。
  @override
  Future<OcrResult> recognizeBytes(List<int> bytes) async {
    final dir = await getTemporaryDirectory();
    final file = File(
      '${dir.path}/ocr_${DateTime.now().microsecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(bytes, flush: true);
    try {
      return await recognizeWithScript(file.path);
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

  @override
  Future<void> dispose() async {
    try {
      await _latin?.close();
      await _cjk?.close();
    } catch (_) {}
    _latin = null;
    _cjk = null;
  }
}
