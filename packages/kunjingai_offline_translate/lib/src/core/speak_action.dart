import 'package:flutter/material.dart';

import '../app/routes.dart';
import '../engine/tts/system_tts.dart';
import '../engine/tts/tts_router.dart';
import '../engine/tts/tts_service.dart';
import 'languages.dart';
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

/// 该语种在**这台设备**上能不能播报。
///
/// 语音场景收窄到 28 种后，其中 2 种（tl/fa）任何平台都只出文字；`th`/`ms`
/// 则**看平台**——iOS 有系统发音人能念，安卓没有路径。所以这里不能只查
/// [Languages.voiceTextOnly]（那是静态表），必须走 [resolveTtsRoute]。
///
/// 不判的话，`th` 在安卓上会先加载 1~2 s 再静默失败 —— 自动播报不该付这段
/// 无谓的等待，手动点则给明确文案。统一走这里判，别在各页各写一遍。
bool canSpeakLang(String? lang) {
  if (lang == null || lang.isEmpty) return false;
  final primary = lang.contains('-') ? lang.split('-').first : lang.toLowerCase();
  if (Languages.voiceTextOnly.contains(primary)) return false;
  return resolveTtsRoute(primary) != TtsRoute.unsupported;
}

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

  // **按需补探，而不是无条件 await。** [canSpeakLang] 读的是发音人缓存，
  // 清单没探过时它一律返回 false —— 端侧没神经模型的 `th` / `ms` 就会掉进
  // 「该语种暂不支持语音播报」，而设备上其实装着泰语发音人。
  //
  // 只在「同步判定落到不支持 + iOS + 还没探过」时才付一次 await：
  // 绝大多数语种（en / zh / ja…）走到这里都是纯同步的，下面所有 context
  // 用法不会跨 async gap。
  var route = resolveTtsRoute(l);
  if (route == TtsRoute.unsupported &&
      SystemTts.platformSupported &&
      !SystemTts.isProbed) {
    await SystemTts.ensureProbed();
    if (!context.mounted) return TtsOutcome.unsupported;
    route = resolveTtsRoute(l);
  }

  // 语种本身就不支持：合成一定失败，没必要让用户等一次加载。
  // 24+4 里那 4 种是「仅文字」的产品设定，给专门文案，别和 27 种表外语种
  // 混成一句「暂不支持语音播报」——用户会觉得是 bug。
  if (!canSpeakLang(l)) {
    final textOnly = Languages.voiceTextOnly.contains(
      l.contains('-') ? l.split('-').first : l.toLowerCase(),
    );
    showProtoToast(context, context.t(textOnly ? 'toast.ttsTextOnly' : 'toast.ttsUnsupported'));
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
  //
  // 走系统发音人的不用等：原生那头是个常驻的 synthesizer，首字约 100 ms，
  // 弹「正在加载语音引擎」反而让用户以为卡了。而且这句话会把「系统发音人
  // 不需要资源包」这件事说反 —— 没装包也能出声，别吓人。
  final cold = !TtsService.instance.isReady;
  if (cold && route != TtsRoute.system) {
    showProtoToast(context, context.t('toast.ttsLoading'));
  }

  final outcome = await TtsService.instance.speak(content, lang: l, tag: tag);
  if (!context.mounted) return outcome;
  switch (outcome) {
    case TtsOutcome.playing:
      break;
    case TtsOutcome.busy:
      break; // 新的一句直接打断旧的，不打扰用户
    case TtsOutcome.noModel:
      // 走到这里说明包状态是 done，但会话建不起来（文件损坏 / 权限）。
      showProtoToast(context, context.t('toast.ttsMissing'));
    case TtsOutcome.noMemory:
      // 包没问题，是进程里放不下第三台引擎：明确说「没声」，别引导去下载。
      showProtoToast(context, context.t('toast.ttsNoMemory'));
    case TtsOutcome.noVoice:
      // 这台设备没装这个语种的系统发音人。**不能**说「内存不足」（用户会去清
      // 后台），也**不能**说「暂不支持」（其实是能修的）。
      showProtoToast(context, context.t('toast.ttsNoVoice'));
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
