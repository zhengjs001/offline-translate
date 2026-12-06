import 'package:flutter/material.dart';

import '../../core/app_state.dart';
import '../../core/lang_download_hub.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/languages.dart';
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
  final hit = Languages.fallback.where((e) => e.code == code).toList();
  if (hit.isEmpty) return context.t('picker.unknown');
  final l = hit.first;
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
