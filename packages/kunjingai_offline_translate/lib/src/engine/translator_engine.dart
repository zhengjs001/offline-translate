import 'dart:async';
import 'dart:math' as math;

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
  /// 有 GMS 但**连不到 Google**，语种模型下不下来。
  ///
  /// 必须和 [modelMissing] 分开：两者现象一样（都是「模型不在本机」），但
  /// 处置完全不同 —— 前者让用户去资源包下载就行，后者去了也下不动，
  /// 会陷进「提示下载 → 下不了 → 再提示下载」的死循环。
  googleUnreachable,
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

  /// 缺模型时**缺的是哪个语种**（原始 code，如 `fr`），其余失败为 null。
  ///
  /// 必须带上：`modelMissing` 原来只有一句「缺少该语种模型」，用户看不出是
  /// 哪个语言、更不知道该去资源包点哪一行。四个翻译页要据此弹
  /// 「缺少法语语言包 → 去下载」，就必须知道具体语种。
  final String? missingLang;

  const TranslateResult.ok(this.text)
      : failure = null,
        missingLang = null;

  const TranslateResult.fail(this.failure, {this.missingLang}) : text = null;

  bool get isOk => text != null;
}

/// 语种模型下载结果。
///
/// 不能只返回 bool：每种失败对用户的意义完全不同，处置动作也不一样。
///
/// 拆成 7 种而不是原来的 4 种，是因为「重试有没有意义」完全取决于原因：
/// 网络类的重试有用，设备类的重试一百次也没用。混在一起就只能给一句
/// 「下载失败，请检查网络」，把没有 GMS 的用户也赶去换 WiFi。
enum ModelDownloadOutcome {
  /// 模型已落盘，可离线使用。
  success,

  /// 探测窗口内没有任何数据流入：网络到不了 Google 的模型 CDN。
  ///
  /// 这是国内直连的典型形态（实测：TCP 连 CDN 节点超时，但插件不报错也不返回）。
  /// 属「这次运气不好」，值得重试，也值得让用户换网再试。
  noTraffic,

  /// 有数据流入过，但中途停住了（滚动窗口内增量低于阈值）。
  ///
  /// 必须和 [timeout] 分开：[timeout] 是「一直在动但太慢」，用户等下去可能
  /// 真能下完；[stalled] 是「已经不动了」，再等一秒都是浪费。
  stalled,

  /// 一直在收数据，但超过总时长上限仍未落盘。
  ///
  /// 和 [noTraffic] 的区别是「确实在下，只是慢」，文案不能说成网络不通。
  timeout,

  /// 设备可用空间不足，下不了。
  ///
  /// 必须前置判定：空间不够时下载会跑满整个超时窗口再失败，用户白等十分钟。
  noSpace,

  /// 语种不在 ML Kit 清单内，或设备根本没有 GMS。
  ///
  /// 这类是「确定性不可用」，重试与换网都无效，只能引导换方案。
  unsupported,

  /// 有 GMS，但模型管理器不应答（被厂商精简、版本过老、或服务被禁用）。
  ///
  /// 和 [unsupported] 的区别：这个是「坏了，也许能救」（更新 / 清缓存），
  /// 那个是「压根没有」。分开才能给出不同的处置建议。
  noGmsHealthy,
}

/// 引擎不可用的两种原因。区分它们是因为处置动作完全不同：
/// 没有 GMS 是「这台机器永远不行」，GMS 不应答是「也许能救（更新 / 清缓存）」。
enum EngineUnavailableReason {
  /// 系统里根本没装 com.google.android.gms。
  noGms,

  /// 装了，但 ModelManager 不应答（被精简 / 版本过老 / 服务被禁用）。
  gmsUnresponsive,
}

/// 翻译引擎抽象（二期只换实现，不改调用方 —— 03 §13.3）。
abstract class TranslatorEngine {
  /// 引擎是否可用（ML Kit 在无 GMS 机型上为 false）。
  Future<bool> isAvailable();

  /// 目标语种模型是否已下载。
  Future<bool> isModelDownloaded(String targetLang);

  /// 触发目标语种模型下载。
  ///
  /// [force] 为 true 时跳过「流量探测」快速判据，直接等到 [downloadTimeout]。
  /// 用于用户看到「网络可能不通」提示后仍想再试一次的场景 —— 少数地区/时段
  /// 确实能下，不该把判断权完全交给一次采样。
  Future<ModelDownloadOutcome> downloadModel(String targetLang, {bool force = false});

  /// 翻译单段文本。
  Future<TranslateResult> translate(String text, {required String sourceLang, required String targetLang});

  /// 释放 Translator 实例（退出页面 / 切语种时调用，释放内存）。
  Future<void> dispose();
}

/// 引擎能力元信息（可选混入）。
///
/// **故意不放进 [TranslatorEngine]**：接口上已经有十来个测试假引擎
/// （`implements TranslatorEngine`），往里加成员会让它们全部编译不过，而且
/// 每加一个假引擎都要补一遍。做成可选混入后，调用方问「这个引擎是谁、支持
/// 哪些语种」时才需要它，取不到就按 ML Kit 处理（历史行为）。
mixin MtEngineMeta {
  /// 引擎标识（`mlkit` / `qwen3`），与 `Languages.forEngine` 同一套词。
  String get id;

  /// 引擎支持的语种；null = 不限制（按语种粒度由引擎自己判）。
  Set<String>? get supportedLangs => null;

  /// 整包型引擎的「包已加载」判定；逐语种型恒为 true。
  bool get packsReady => true;
}

/// 读引擎标识，未混入 [MtEngineMeta] 的假引擎按 ML Kit 处理。
String engineIdOf(TranslatorEngine engine) =>
    engine is MtEngineMeta ? (engine as MtEngineMeta).id : 'mlkit';

/// 读引擎支持的语种集合（null = 不限制）。
Set<String>? supportedLangsOf(TranslatorEngine engine) =>
    engine is MtEngineMeta ? (engine as MtEngineMeta).supportedLangs : null;

/// 引擎的模型是否就绪。
bool packsReadyOf(TranslatorEngine engine) =>
    engine is MtEngineMeta ? (engine as MtEngineMeta).packsReady : true;

/// 从 cornerPoints 的 P0→P1 向量量化出 0/1/2/3 个四分之一圈。
///
/// 0 = 横排左到右，1 = 竖排上到下，2 = 横排右到左，3 = 竖排下到上。
/// ML Kit 的角点顺序固定（顺时针，P0 为文字流起点），所以这一条边就是
/// 文字的走向。抽成纯函数便于单测覆盖四个方向。
int quarterTurnFromVector(num dx, num dy) {
  // 用 floor(x + 0.499999) 而不是 round()：Dart 的 round() 对恰好 .5 会
  // 向上取整，导致正右方向 (dx=1,dy=0) 被错判成 90°。
  final raw = (math.atan2(dy, dx) + math.pi / 4) / (math.pi / 2);
  final quarter = (raw + 0.499999).floor();
  return ((quarter % 4) + 4) % 4;
}

/// ML Kit 识别出的 RTL 语言码（含 iOS 可能回传的 `iw` 别名）。
const Set<String> kRtlLanguageCodes = {
  'ar', 'he', 'iw', 'fa', 'ur', 'ps', 'sd', 'yi', 'ckb',
};

/// 只要任一个识别语言属于 RTL，就按 RTL 排版译文。
bool languagesAreRtl(List<String> codes) => codes.any(
      (c) => kRtlLanguageCodes.contains(
            c.toLowerCase().split(RegExp(r'[-_]')).first,
          ),
    );

/// OCR 结果：整图文本 + 逐块（供拍照译文原地替换）。
class OcrBlock {
  final String text;
  /// 归一化包围盒：left/top/width/height，取值 0~1，相对原图。
  final double left, top, width, height;

  /// 文字走向：0/90/180/270 度（由 cornerPoints 量化）。
  final int angle;

  /// 识别语言是否 RTL（阿拉伯语 / 希伯来语等）。
  final bool rtl;

  const OcrBlock({
    required this.text,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.angle = 0,
    this.rtl = false,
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
  ///
  /// [lang] 是**源语种码**（App 语种表里的 code），实现方据此选脚本识别器。
  /// 传 null 时按拉丁处理。OCR 按文字系统分模型，所以这个参数不是可选的礼貌
  /// 参数——不传就只能猜，而猜错的表现是「拍到了但一个字都没认出来」。
  Future<OcrResult> recognize(String imagePath, {String? lang});
  /// 识别内存图片字节（相机返回的 XFile / 内置示例图等无需先落盘给调用方）。
  Future<OcrResult> recognizeBytes(List<int> bytes, {String? lang});
  Future<void> dispose();
}
