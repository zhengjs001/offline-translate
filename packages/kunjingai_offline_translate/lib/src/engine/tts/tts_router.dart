/// 语种 → 端侧 TTS 引擎路由（方案 B §2.1）。
///
/// 用户不选引擎：`zh` 走中文引擎（MeloTTS），其余能覆盖的 31 种走
/// Supertonic，剩下的直接判「不支持」，由 UI 置灰而不是硬合成出乱码音频。
///
/// 这份名单取自 Supertonic-3 模型卡 `cardData.language`（恰好 31 项），不是凭印象写
/// 的 —— 与 [Languages] 的 59 个 BCP-47 代码逐条比对过：31 项全部存在于语种表内，
/// 加上中文共 32 种可播，剩余 27 种不可播。
library;

/// 语音合成资源包的 index id（同时用作资源页的 UI id）。
///
/// 中文引擎（Kokoro）与 31 语种引擎（Supertonic-3）已经**合包**成一个 `tts.all`：
/// 一次下载、一张卡片、一条进度。两个引擎在同目录下按子目录分层
/// （中文在包根、多语种在 `onnx/`），互不干扰。
const String kMultiTtsPkgId = 'tts.all';

/// Supertonic 3 覆盖的 31 种语言（BCP-47）。
///
/// **不含 `zh`**（走中文引擎），**也不含 `fa`** —— 该模型卡宣称支持 20 种、
/// 含波斯语，但其 int8 包 README 的 Known limitations 明写 "English / Chinese /
/// Japanese only"，所以 `fa` 在阶段 0 验证通过前一律按不支持处理。
const Set<String> kSupertonicLangs = {
  'en', 'ko', 'ja', 'ar', 'bg', 'cs', 'da', 'de', 'el', 'es',
  'et', 'fi', 'fr', 'hi', 'hr', 'hu', 'id', 'it', 'lt', 'lv',
  'nl', 'pl', 'pt', 'ro', 'ru', 'sk', 'sl', 'sv', 'tr', 'uk',
  'vi',
};

/// 某个语种的播报由谁承担。
enum TtsRoute {
  /// 中文：中文引擎（索引里 `kind=tts` 且 `default:true` 的那条）。
  zh,

  /// 其余 31 种：多语种包 [kMultiTtsPkgId]。
  multi,

  /// 剩下 27 种（含待验证的 `fa`）：无法合成，UI 应置灰/提示，不能硬播。
  unsupported,
}

/// 路由判定。未知/空的语种码一律按不支持处理，避免静默降级成别的语言。
TtsRoute ttsRouteFor(String? lang) {
  if (lang == null || lang.isEmpty) return TtsRoute.unsupported;
  // 语种表用的是 `zh`，但历史数据里出现过 `zh-CN` / `zh-Hans`，按主语言码归一。
  final primary = lang.contains('-') ? lang.split('-').first : lang;
  if (primary == 'zh') return TtsRoute.zh;
  if (kSupertonicLangs.contains(primary)) return TtsRoute.multi;
  return TtsRoute.unsupported;
}
