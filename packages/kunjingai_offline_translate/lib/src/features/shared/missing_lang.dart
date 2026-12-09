import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../core/app_state.dart';
import '../../core/lang_download_hub.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/languages.dart';
import '../../engine/translator_engine.dart';
import 'proto_dialogs.dart';
import 'proto_widgets.dart';

/// 语种显示名（中文界面给中文名，英文界面给英文名）。
///
/// 四个翻译页原来各有一份私有 `_langName`，实现逐字相同。弹窗要说
/// 「缺少**法语**语言包」，语种名就不能各页各写一套。
///
/// **与语种栏的差异是有意的**：语种栏按原型把英文固定写成 `English`
/// （「中文 → English」），那是一个**标签**；这里要拼进一句话，中文界面
/// 写「缺少 English 语言包」是中式夹英，写「缺少英语语言包」才自然。
String langDisplayName(BuildContext context, String code) {
  final l = Languages.byCode(code);
  if (l == null) return context.t('picker.unknown');
  return AppStrings.of(context).isEn ? l.en : l.zh;
}

/// 缺语种模型时的统一弹窗：说清楚**缺哪个语言**，点「去下载」就直接下它。
///
/// 取代原来的 footer toast「缺少该语种模型，请到资源包下载后重试」：
/// 那句话有三个问题 —— 没说是哪个语种；让用户自己去资源页 59 行里找；
/// 找到了还得再点一次「下载」，中间任何一步断了都会被当成「这功能坏了」。
///
/// 现在：标题写「缺少法语语言包」，一个按钮直接把该语种入队
/// （`LangDownloadHub.start`），进度在资源页 / 通知栏可见。
///
/// 四个翻译页共用：文字、拍照在用户点「翻译」时触发；同传、面对面在
/// 第一句译文落不下来时触发（那边每句都会失败，调用方自己节流）。
Future<void> showMissingLangDialog(
  BuildContext context,
  String langCode, {
  AppState? state,
}) async {
  if (!context.mounted) return;
  final app = state ?? AppScope.of(context);
  final name = langDisplayName(context, langCode);
  final hub = app.langHub;

  // 已在下 / 已下好就不再问：语音页每句都会走到这里，反复弹「去下载」
  // 会把字幕整块盖住。只回一句现状即可。
  switch (hub.stateOf(langCode)) {
    case LangDlState.downloading:
    case LangDlState.queued:
      showProtoToast(context, context.t('langPack.busy', {'lang': name}));
      return;
    case LangDlState.done:
      // 标记说下好了、引擎却说没模型：多半是刚下完还没被探测刷新，或
      // GMS 把模型清了。提示重试一次，比让用户再下一遍 30 MB 更合适。
      showProtoToast(context, context.t('langPack.ready', {'lang': name}));
      return;
    case LangDlState.idle:
      break;
  }

  final action = await showGateDialog(
    context,
    icon: 'download',
    title: context.t('langPack.missingTitle', {'lang': name}),
    subtitle: context.t('langPack.missingSub', {'lang': name}),
    okText: context.t('gd.download'),
    result: 'download',
  );
  if (action != 'download') return;

  // `markMissing` 只在状态是 done 时才退回 idle（防御：状态表与磁盘不一致）。
  hub.markMissing(langCode);
  hub.start(langCode);
  if (!context.mounted) return;
  showProtoToast(context, context.t('langPack.started', {'lang': name}));
}

/// 开麦前的语言包预检：两个语种的模型都在就放行，缺哪个就弹哪个。
///
/// **为什么要加这一道**：听译 / 面对面原来是「第一句译文落不下来」才弹窗 ——
/// 用户对着手机说完一整句，换来的是一行「—」加一个弹窗，那句话白说了，还得
/// 重说一遍。拍照 / 文字页在点「翻译」的那一刻就拦，语音页没理由等到说完。
///
/// 返回 false = 现在别开麦。缺包已经弹过窗（用户可能已经点了「去下载」），
/// 下载期间开麦只会录到一堆翻不出来的句子；等它下完再点一次即可。
///
/// **按引擎分流**（见 FR-8）：ML Kit 是逐语种判定，Qwen3 是整包判定。把整包
/// 当成逐语种来问，会在包已下好时说「缺中文包」，让用户再下一遍。
///
/// 引擎整体不可用（无 GMS / 通道不通）时**直接放行**：那不是「缺包」，推用户
/// 去下载只会让他下个空。那种情况由各页原有的「设备不支持离线」提示处理。
Future<bool> ensureLangPacksReady(
  BuildContext context, {
  required String src,
  required String tgt,
  TranslatorEngine? engine,
  AppState? state,
}) async {
  if (!context.mounted) return false;
  final app = state ?? AppScope.of(context);
  final mt = engine ?? app.translatorEngine;

  // 闸 3：选中 Qwen3 但整包其实用不了（包坏了 / 被系统清了）→ 回退 ML Kit，
  // 让用户至少还能翻（前提是他下过语种包）。两条都不通时不拦，交给翻译失败
  // 的既有提示，避免在这里误报。
  if (engineIdOf(mt) == MtEngineId.qwen3) {
    if (await mt.isAvailable()) return true;
    if (!context.mounted) return false;
    await showMissingMtPackDialog(context, app);
    return false;
  }

  if (!await mt.isAvailable()) return true;

  // 并行问两个：串行要两次通道往返，点麦克风的手感会被拖慢一截。
  final ready = await Future.wait([
    mt.isModelDownloaded(src),
    mt.isModelDownloaded(tgt),
  ]);
  if (ready[0] && ready[1]) return true;
  if (!context.mounted) return false;

  // 与 `MlkitTranslatorEngine.translate` 同一条规则：两边都缺时报目标语言 ——
  // 用户要的是看懂译文，先把目标侧补上才有意义。
  await showMissingLangDialog(context, ready[1] ? src : tgt, state: app);
  return false;
}

/// 整包（Qwen3）未就绪时的提示：**不提供「下载」按钮**。
///
/// 768 MB 的整包下载要进资源页看进度、可暂停、可断点续传，塞进一个弹窗里
/// 只会得到「点了没反应」。所以只做一件事：说清缺什么，把人送到资源页。
Future<void> showMissingMtPackDialog(BuildContext context, [AppState? state]) async {
  final action = await showGateDialog(
    context,
    icon: 'download',
    title: context.t('mtPack.missingTitle'),
    subtitle: context.t('mtPack.missingSub'),
    okText: context.t('mtPack.goto'),
    result: 'resources',
  );
  if (action != 'resources' || !context.mounted) return;
  await Navigator.of(context).pushNamed(AppRoutes.resources);
}
