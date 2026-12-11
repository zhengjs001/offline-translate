/// 语种 → 端侧 TTS 引擎路由（方案 B §2.1）。
///
/// 用户不选引擎：`zh` 走中文引擎（Kokoro），其余能覆盖的 31 种走
/// Supertonic，剩下的直接判「不支持」，由 UI 置灰而不是硬合成出乱码音频。
///
/// 这份名单取自 Supertonic-3 模型卡 `cardData.language`（恰好 31 项），不是凭印象写
/// 的 —— 与 [Languages] 的 59 个 BCP-47 代码逐条比对过：31 项全部存在于语种表内，
/// 加上中文共 32 种可播，剩余 27 种不可播。
library;

import 'package:flutter/foundation.dart';

import '../../core/device_tier.dart';
import 'system_tts.dart';

/// iOS 上是否**优先**用系统发音人（AVSpeechSynthesizer），而不是神经引擎。
///
/// 2026-12-10 定稿：`是`。按 `产品需求/doc/13-语音播报方案-1210.md` 的判定流程，
/// iOS 第一层就是「有系统发音人？」—— 有就直接出声，零内存成本。
///
/// 代价（文档第六节已列）：iOS 语音页里神经引擎基本用不上，`tts.all` 那 517 MB
/// 在 iOS 上不再被语音路径使用。收益是 iPhone 12 这类 4 GB 机不再每句都撞内存
/// 闸门，也不会因为放不下而整段静音。
///
/// **要改回「模型优先、系统发音人只作兜底」，把这里改成 false 即可** ——
/// [resolveTtsRoute] 是唯一读它的地方，[ttsRouteFor] 的纯函数语义不受影响。
const bool kIosPreferSystemVoice = true;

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

  /// iOS 系统发音人（`AVSpeechSynthesizer`）：零本进程内存。
  ///
  /// 两类语种会落到这里：
  /// - 端侧**没有**神经模型的 `th` / `ms`（28 种语音语种里的 2 种，iOS 有发音人）；
  /// - [kIosPreferSystemVoice] 为 true 时，本机装了发音人的**所有**语种
  ///   （第一层就命中，不再为「音色好一档」去付几百 MB）。
  ///
  /// 这个路由不需要任何资源包，[TtsRoute] 的调用方要把它当「可以播」处理，
  /// 别因为依赖集为空就判成「不能播」。
  system,

  /// 剩下 29 种（含 `tl` / `fa`）：无模型、且本机没有发音人，UI 应置灰/提示，
  /// 不能硬播。
  unsupported,
}

/// 路由判定（**纯函数**，只看模型覆盖，不看平台 / 设备状态）。
///
/// 未知/空的语种码一律按不支持处理，避免静默降级成别的语言。
///
/// 单测与「这个语种理论上能不能合成」的口径都用它：它故意不掺平台判断，
/// 否则同一份断言在 iOS / 安卓 CI 上结论不同。要问「这台机器现在能不能播」，
/// 用 [resolveTtsRoute]。
TtsRoute ttsRouteFor(String? lang) {
  if (lang == null || lang.isEmpty) return TtsRoute.unsupported;
  // 语种表用的是 `zh`，但历史数据里出现过 `zh-CN` / `zh-Hans`，按主语言码归一。
  final primary = lang.contains('-') ? lang.split('-').first : lang;
  if (primary == 'zh') return TtsRoute.zh;
  if (kSupertonicLangs.contains(primary)) return TtsRoute.multi;
  return TtsRoute.unsupported;
}

/// 这台设备现在该用谁播报 [lang]（[ttsRouteFor] 叠加平台与已装发音人）。
///
/// 判定顺序：
/// 1. [kIosPreferSystemVoice] 且本机有该语种发音人 → [TtsRoute.system]；
/// 2. 端侧有模型 → [TtsRoute.zh] / [TtsRoute.multi]；
/// 3. 没模型但有发音人（`th` / `ms`）→ [TtsRoute.system]；
/// 4. 都没有 → [TtsRoute.unsupported]。
///
/// **发音人探测没跑完时 [SystemTts.canSpeak] 返回 false**，于是第 1 步落到第 2 步
/// —— 宁可先走神经引擎，也不要承诺一个还没验证过的发音人。App 启动时应预热一次
/// [SystemTts.voiceLangs]，让第 1 步从第一句起就生效。
///
/// 安卓：`SystemTts.platformSupported` 为 false，永远返回第 2/4 步的结果。
TtsRoute resolveTtsRoute(String? lang) {
  final base = ttsRouteFor(lang);
  if (kIosPreferSystemVoice && SystemTts.canSpeak(lang)) return TtsRoute.system;
  if (base != TtsRoute.unsupported) {
    // 安卓小内存机（标称 4 GB，`totalMem` 实测 3.6~3.9 GB）一条都不给播。
    //
    // 语音页里 ASR + MT 已在册，再进一台 400~650 MB 的神经 TTS 必然撞 LMK，
    // 表现是「点一句崩一次」。静态门槛挡在入口，比运行到一半被系统杀掉诚实。
    // 资源页那张 TTS 卡片同样按这个门槛置灰（「需 5 GB」），两处口径一致。
    if (!_androidRamAllowsNeuro) return TtsRoute.unsupported;
    return base;
  }
  if (SystemTts.canSpeak(lang)) return TtsRoute.system;
  return TtsRoute.unsupported;
}

/// 异步版 [resolveTtsRoute]：**先把发音人清单探一次，再判**。
///
/// 所有「点下去要出声」的入口（`speakText` / `TtsService.speak` / `warmUp`）
/// 都该走它。原因见 [SystemTts.ensureProbed]：同步版的 [canSpeak] 在清单没探过
/// 时返回 false，而 `th` / `ms` 这种端侧没模型的语种会因此被判
/// `unsupported` —— 表现就是「设备明明有泰语发音人，点喇叭却说暂不支持」。
///
/// 探过之后是一次同步返回（`_probed` 为 true 直接短路），不影响每句播报的开销。
/// 安卓上 [SystemTts.platformSupported] 为 false，`ensureProbed` 立即返回，
/// 语义与同步版完全一致。
Future<TtsRoute> resolveTtsRouteAsync(String? lang) async {
  if (!SystemTts.isProbed) await SystemTts.ensureProbed();
  return resolveTtsRoute(lang);
}

/// 安卓整机内存够不够跑神经 TTS。非安卓 / 没探到内存一律放行。
bool get _androidRamAllowsNeuro {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return true;
  final ram = DeviceProbe.cachedTotalRamMb;
  if (ram == null) return true; // 探测失败不能锁死功能
  return ram >= kNeuroTtsMinRamMb;
}
