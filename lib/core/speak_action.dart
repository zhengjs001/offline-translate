import 'package:flutter/material.dart';

import '../app/router.dart';
import '../engine/tts/tts_router.dart';
import '../engine/tts/tts_service.dart';
import '../features/shared/proto_dialogs.dart';
import '../features/shared/proto_widgets.dart';
import 'app_state.dart';
import 'l10n/app_strings.dart';

/// 播报按钮的统一入口：路由校验 → 缺包引导 → 合成 → 播放 → 按结果给提示。
///
/// 三个页面（文字、听译、面对面、历史详情）的播报按钮共用一份，避免各写一遍
/// 「资源没下载 / 这句没可读内容 / 合成失败」三种提示还写岔。
///
/// [lang] 是给拉丁系语言用的提示（en/es/fr/it/pt 光看字形分不出来）；
/// 中日韩印地语会按脚本自动识别，不传也行。
///
/// [tag] 是这条内容的身份，透传给 [TtsService.speak] 用于点亮「哪一条在播」。
/// 同一屏可能出现两段一模一样的译文（同传里用户常把同一句说两遍），
/// 不传就会两条一起亮、一起禁点。
Future<TtsOutcome> speakText(
  BuildContext context,
  String text, {
  String? lang,
  Object? tag,
}) async {
  final content = text.trim();
  if (content.isEmpty) {
    showProtoToast(context, context.t('toast.ttsUnsupported'));
    return TtsOutcome.unsupported;
  }
  final l = lang ?? TtsService.detectLang(content);

  // 语种本身就不支持（27 种）：合成一定失败，没必要让用户等一次加载。
  if (ttsRouteFor(l) == TtsRoute.unsupported) {
    showProtoToast(context, context.t('toast.ttsUnsupported'));
    return TtsOutcome.unsupported;
  }

  // 缺包是「点了没声音」里最常见的一种。只弹一句「请先下载」用户也不知道
  // 去哪下、要下多大 —— 这里直接给出体积 + 一键跳资源页。
  //
  // 用 [AppScope.read] 而不是 `of`：这是 onTap 回调，建立依赖没有意义，
  // 而且回调可能在页面 dispose 之后才跑到这一行。
  final state = AppScope.read(context);
  final missing = state?.missingPkgForLang(l);
  if (state != null && missing != null) {
    final go = await _askPack(context, state, missing);
    if (go && context.mounted) {
      await Navigator.of(context).pushNamed(AppRoutes.resources);
    }
    return TtsOutcome.noModel;
  }

  // 首次播报要先建 ONNX 会话（1~3s），这段时间屏幕上什么都没有，
  // 用户会以为按钮坏了。先给一句「正在加载」，再进合成。
  final cold = !TtsService.instance.isReady;
  if (cold) showProtoToast(context, context.t('toast.ttsLoading'));

  final outcome = await TtsService.instance.speak(content, lang: l, tag: tag);
  if (!context.mounted) return outcome;
  switch (outcome) {
    case TtsOutcome.playing:
      break;
    case TtsOutcome.busy:
      break; // 新的一句直接打断旧的，不打扰用户
    case TtsOutcome.noModel:
      // 走到这里说明包状态是 done，但会话建不起来（内存不足 / 文件损坏）。
      showProtoToast(context, context.t('toast.ttsMissing'));
    case TtsOutcome.unsupported:
      showProtoToast(context, context.t('toast.ttsUnsupported'));
    case TtsOutcome.failed:
      showProtoToast(context, context.t('toast.ttsFail'));
    case TtsOutcome.stopped:
      break; // 用户自己按的停，不需要再弹提示
  }
  return outcome;
}

/// 缺包确认。返回 true 表示用户点了「去下载」。
Future<bool> _askPack(BuildContext context, AppState state, String pkgId) async {
  // 体积取索引里的 totalBytes（换算成 MB），不是写死的常量 —— 包换版本时
  // 弹窗上的数字要跟着变，写死迟早和资源页对不上。
  final mb = state.downloadSizeMB(pkgId).total;
  final ok = await showDialog<bool>(
    context: context,
    barrierColor: Colors.transparent,
    builder: (ctx) => Material(
      color: Colors.transparent,
      child: ProtoDialog(
        icon: 'doc',
        title: ctx.t('tts.pack.title'),
        subtitle: '${ctx.t('tts.pack.body')} $mb MB',
        cancelText: ctx.t('res.cancel'),
        okText: ctx.t('tts.pack.go'),
        onMaskTap: () => Navigator.of(ctx).pop(false),
        onCancel: () => Navigator.of(ctx).pop(false),
        onOk: () => Navigator.of(ctx).pop(true),
      ),
    ),
  );
  return ok ?? false;
}
