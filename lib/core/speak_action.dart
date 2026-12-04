import 'package:flutter/widgets.dart';

import '../engine/tts/tts_service.dart';
import '../features/shared/proto_widgets.dart';
import 'l10n/app_strings.dart';

/// 播报按钮的统一入口：合成 → 播放 → 按结果给提示。
///
/// 三个页面（文字、听译、面对面、历史详情）的播报按钮共用一份，避免各写一遍
/// 「资源没下载 / 这句没可读内容 / 合成失败」三种提示还写岔。
///
/// [lang] 是给拉丁系语言用的提示（en/es/fr/it/pt 光看字形分不出来）；
/// 中日韩印地语会按脚本自动识别，不传也行。
Future<TtsOutcome> speakText(BuildContext context, String text, {String? lang}) async {
  // 首次播报要先建 232MB 的 ONNX 会话（1~3s），这段时间屏幕上什么都没有，
  // 用户会以为按钮坏了。先给一句「正在加载」，再进合成。
  final cold = !TtsService.instance.isReady;
  if (cold) showProtoToast(context, context.t('toast.ttsLoading'));

  final outcome = await TtsService.instance.speak(text, lang: lang);
  if (!context.mounted) return outcome;
  switch (outcome) {
    case TtsOutcome.playing:
      break;
    case TtsOutcome.busy:
      break; // 新的一句直接打断旧的，不打扰用户
    case TtsOutcome.noModel:
      showProtoToast(context, context.t('toast.ttsMissing'));
    case TtsOutcome.unsupported:
      showProtoToast(context, context.t('toast.ttsUnsupported'));
    case TtsOutcome.failed:
      showProtoToast(context, context.t('toast.ttsFail'));
  }
  return outcome;
}
