import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/languages.dart';
import '../../engine/translator_engine.dart';
import 'proto_dialogs.dart';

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
  // 2026-12-10 起没有「按语种下载」，任何语种缺模型都指向同一个整包。
  // 保留旧签名兼容既有调用点，langCode 不再参与判定。
  await showMissingMtPackDialog(context, state);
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
/// 单引擎（Qwen3）整包判定：包就绪才放行，没就绪就引导去资源页下载。
/// 不再有「逐语种模型」「无 GMS 回退」这两条历史分支。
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
  if (await mt.isAvailable()) return true;
  if (!context.mounted) return false;
  await showMissingMtPackDialog(context, app);
  return false;
}

/// 整包（Qwen3）未就绪时的提示：**不提供「下载」按钮**。
///
/// 542 MB 的整包下载要进资源页看进度、可暂停、可断点续传，塞进一个弹窗里
/// 只会得到「点了没反应」。所以只做一件事：说清缺什么，把人送到资源页。
Future<void> showMissingMtPackDialog(BuildContext context, [AppState? state]) async {
  final action = await showGateDialog(
    context,
    icon: 'download',
    title: context.t('mtPack.missingTitle'),
    okText: context.t('mtPack.goto'),
    result: 'resources',
  );
  if (action != 'resources' || !context.mounted) return;
  // 与 speak_action 同口径：走 AppNav（客户没配路由表也能进 + 统一横滑转场）
  await AppNav.go(context, AppRoutes.resources);
}
