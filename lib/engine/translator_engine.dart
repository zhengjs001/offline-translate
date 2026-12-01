import 'dart:async';

/// 翻译结果 / 失败原因（03 §8.1 管线 A 的错误透传约定）。
enum TranslateFailure {
  /// 目标语种不在 ML Kit 支持范围，或模型未下载。
  langUnsupported,
  /// 设备无 GMS / 通道不可用。
  engineUnavailable,
  /// 语种模型尚未下载（有 GMS 但模型不在本机，需要先联网拉包）。
  ///
  /// 必须和 [timeout] 分开：模型缺失时 ML Kit 会一直等下载，最后落到 12s
  /// 超时，提示成「设备性能不足」——国内网络访问不到 Google 时天天复现，
  /// 用户和我们都容易被带偏。
  modelMissing,
  /// 推理超时 / 设备性能不足。
  timeout,
  /// 文本为空或超出可处理范围。
  badInput,
  /// 其他未分类错误。
  unknown,
}

class TranslateResult {
  final String? text;
  final TranslateFailure? failure;
  const TranslateResult.ok(this.text) : failure = null;
  const TranslateResult.fail(this.failure) : text = null;

  bool get isOk => text != null;
}

/// 翻译引擎抽象（二期只换实现，不改调用方 —— 03 §13.3）。
abstract class TranslatorEngine {
  /// 引擎是否可用（ML Kit 在无 GMS 机型上为 false）。
  Future<bool> isAvailable();

  /// 目标语种模型是否已下载。
  Future<bool> isModelDownloaded(String targetLang);

  /// 触发目标语种模型下载；返回是否成功。
  Future<bool> downloadModel(String targetLang);

  /// 翻译单段文本。
  Future<TranslateResult> translate(String text, {required String sourceLang, required String targetLang});

  /// 释放 Translator 实例（退出页面 / 切语种时调用，释放内存）。
  Future<void> dispose();
}

/// OCR 结果：整图文本 + 逐块（供拍照译文叠加定位）。
class OcrBlock {
  final String text;
  /// 归一化包围盒：left/top/width/height，取值 0~1，相对原图。
  final double left, top, width, height;
  const OcrBlock({
    required this.text,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });
}

class OcrResult {
  final String fullText;
  final List<OcrBlock> blocks;
  const OcrResult({required this.fullText, required this.blocks});
}

/// OCR 服务抽象（W7 拍照链路）。
abstract class OcrService {
  Future<bool> isAvailable();
  /// 识别本地图片文件的文本。
  Future<OcrResult> recognize(String imagePath);
  /// 识别内存图片字节（相机返回的 XFile / 内置示例图等无需先落盘给调用方）。
  Future<OcrResult> recognizeBytes(List<int> bytes);
  Future<void> dispose();
}
