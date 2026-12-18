import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../core/speak_action.dart';
import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../api/kunjingai_theme.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/screen_awake.dart';
import '../../core/text_utils.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/translator_engine.dart';
import '../../engine/tts/tts_service.dart';
import '../shared/missing_lang.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-text：语种栏 + 输入框 + 清空/翻译 + 译文区 + 复制，1:1 还原。
/// 二期 W7：翻译走真实管线 A（ML Kit 引擎 + 清洗分片），失败按原因提示。
class TextPage extends StatefulWidget {
  const TextPage({super.key, this.engine});

  /// 测试注入用；为空时走真机 ML Kit。
  ///
  /// 留这个口子是为了能端到端验「点翻译 → 缺语种弹窗 → 去下载真的下这个语种」，
  /// 否则平台通道在单测里没有响应，永远走不到 modelMissing 分支。
  final TranslatorEngine? engine;

  @override
  State<TextPage> createState() => _TextPageState();
}

class _TextPageState extends State<TextPage> {
  final _controller = TextEditingController();
  String _result = '';
  bool _saved = false;
  bool _busy = false;
  /// W7：真实引擎与管线。
  ///
  /// **不再自己 new、也不再在页面销毁时 dispose**：引擎现在由 `AppState` 按用户
  /// 选择统一持有（唯一 Qwen3 int4），页面各建一个会让 Qwen3 的 542 MB
  /// 被四份实例叠起来。`widget.engine` 仍是最优先的注入口（测试用）。
  TranslatorEngine? _engineRef;
  TranslatorEngine get _engine =>
      _engineRef ??= widget.engine ?? AppScope.of(context).translatorEngine;
  late final PipelineA _pipeline = PipelineA(_engine);

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮（引用计数，见 ScreenAwake）。
    unawaited(ScreenAwake.hold());
    // TC-TX-06：有原文或译文且未保存时，离开需确认。
    AppNav.registerUnsaved(
      AppRoutes.text,
      () => !_saved && (_result.isNotEmpty || _controller.text.trim().isNotEmpty),
      onSaved: () => setState(() => _saved = true),
      onSave: () async => _saveToHistory(),
      onLeave: _teardown,
    );
  }

  /// W7：保存真实原文与译文到历史（覆盖 AppNav 的桩保存）。
  void _saveToHistory() {
    final state = AppScope.of(context);
    final src = _controller.text.trim();
    if (src.isEmpty && _result.isEmpty) return;
    final pair = state.langPair(AppRoutes.text);
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hhmm = '${two(now.hour)}:${two(now.minute)}';
    final summary = '文字翻译 · ${pair.$1}→${pair.$2}';
    state.addHistory(HistoryEntry(
      type: '文字翻译',
      summary: summary,
      meta: '${_pipelineSourceChunks()} 句 · $hhmm',
      src: src,
      mt: _result,
      key: 'text-$hhmm',
      // 同拍照页：不传就落到默认 zh→en，详情页的语言胶囊会跟列表对不上。
      srcLang: pair.$1,
      tgtLang: pair.$2,
      createdAt: now.millisecondsSinceEpoch,
    ));
  }

  int _pipelineSourceChunks() {
    final n = TextUtils.chunk(_controller.text.trim()).length;
    return n < 1 ? 1 : n;
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对。
    unawaited(ScreenAwake.release());
    AppNav.unregisterUnsaved(AppRoutes.text);
    // 共享引擎不能在这里释放：另一个页面还在用它。
    _controller.dispose();
    super.dispose();
  }

  /// W7：真实翻译。失败按原因给出可定位提示，不静默吞错。
  Future<void> _translate() async {
    // 点「翻译」立刻收键盘（真机反馈：键盘一直挂着，把译文区挡掉一半）。
    // 放在最前面才算「点了就收」——包括输入为空只弹 toast 的情况，否则键盘
    // 会在 toast 底下赖着不走。
    // 用 primaryFocus 而不是 FocusScope.of(context)：按钮回调时拿到的 scope
    // 未必是输入框所在那层，收不掉它。
    FocusManager.instance.primaryFocus?.unfocus();
    final input = _controller.text.trim();
    if (input.isEmpty) {
      showProtoToast(context, context.t('text.emptySrc'));
      return;
    }
    if (_busy) return;
    final state = AppScope.of(context);
    // langPair 已保证源/目标不会相同（撞车时 AppState 会静默纠正），不再拦截。
    final pair = state.langPair(AppRoutes.text);
    setState(() => _busy = true);
    try {
      final r = await _pipeline.translateText(
        input,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      if (!mounted) return;
      if (r.isOk) {
        setState(() {
          _result = r.translation!;
          _saved = false;
        });
        return;
      }
      // 缺语种模型：不给 toast，弹窗点名缺哪个语言并直接可下（四页统一口径）。
      if (r.failure == TranslateFailure.modelMissing) {
        await showMissingLangDialog(context, r.missingLang ?? pair.$2);
        return;
      }
      // 唯一的翻译引擎就是 Qwen3 整包：用不了只可能是包没下好/坏了，
      // 引导去资源页（弹窗里写了约 542 MB 与可暂停），不再有引擎回退。
      if (r.failure == TranslateFailure.engineUnavailable) {
        await showMissingMtPackDialog(context);
        return;
      }
      final msg = switch (r.failure) {
        TranslateFailure.engineUnavailable => context.t('mt.engineUnavailable'),
        TranslateFailure.langUnsupported => context.t('mt.langUnsupported'),
        TranslateFailure.timeout => context.t('mt.timeout'),
        TranslateFailure.modelMissing => context.t('mt.modelMissing'),
        TranslateFailure.googleUnreachable => context.t('mt.googleUnreachable'),
        TranslateFailure.badInput => context.t('text.emptySrc'),
        _ => context.t('mt.failed'),
      };
      if (mounted) showProtoToast(context, msg);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 打开语种弹窗（选择源 / 目标），结果写入全局状态。
  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.text);
    final current = isSrc ? pair.$1 : pair.$2;
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: current,
      // 语种表随引擎变：ML Kit 59 种 / Qwen3 119 种（FR-6）。
      languages: state.languagesFor(AppRoutes.text, isSource: isSrc),
    );
    if (picked == null || !mounted) return;
    // 选到与另一侧相同的语言时不再弹提示、不再拒绝写入：setLang 会把
    // 「没被改动的那一侧」静默换成默认语言（改源→目标给 English，反之给中文）。
    state.setLang(AppRoutes.text, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
  }

  String _langName(String code) {
    // 查的是「两个引擎的并集」：Qwen3 独有的粤语、柬埔寨语也要能显示名字。
    final l = Languages.byCode(code);
    if (l == null) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.code == 'en') return l.en;
    return AppStrings.of(context).isEn ? l.en : l.zh;
  }

  /// 收尾：停掉正在朗读的译文。**不做导航**。
  ///
  /// 与 [_leavePage] 分开，是因为宿主从 SDK 外面退出时也要停播报，
  /// 但不该动宿主的导航栈（见 `KunjingAiRouter.close()`）。
  Future<void> _teardown() => TtsService.instance.stop();

  /// 离开前收尾：先停掉正在朗读的译文，再交给 AppNav 弹保存确认。
  ///
  /// 不收尾的话，保存确认框浮上来时还在念；用户点「不保存」走后，声音仍会
  /// 从已经离开的页面里继续飘出来。系统返回键 / 手势也走这里（PopScope）。
  Future<void> _leavePage() async {
    await _teardown();
    if (!mounted) return;
    await AppNav.back(context, from: AppRoutes.text);
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 系统返回键 / 返回手势也必须过保存确认，不能绕过。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_leavePage());
      },
      child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
        body: SafeArea(top: false,
          child: Column(
            children: [
              ProtoTopNav(title: context.t('text.title'), from: AppRoutes.text),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                  child: Column(
                    children: [
                      AnimatedBuilder(
                        animation: AppScope.of(context),
                        builder: (context, _) {
                          final pair = AppScope.of(context).langPair(AppRoutes.text);
                          return LangBar(
                            src: _langName(pair.$1),
                            tgt: _langName(pair.$2),
                            swappable: false,
                            onTapSrc: () => _pickLang(true),
                            onTapTgt: () => _pickLang(false),
                            onSwap: () =>
                                AppScope.of(context).swapLangs(AppRoutes.text),
                          );
                        },
                      ),
                      // .text-input min-height 150 radius 18
                      Container(
                        width: double.infinity,
                        constraints: const BoxConstraints(minHeight: 150),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: p.panel2,
                          border: KunjingAiTheme.config.value.hairlineBorder
                              ? Border.all(color: p.line)
                              : null,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: TextField(
                          controller: _controller,
                          maxLines: null,
                          style: TextStyle(fontSize: 15, color: p.t1, height: 1.5),
                          decoration: InputDecoration(
                            hintText: context.t('text.placeholder'),
                            hintStyle: TextStyle(fontSize: 15, color: p.t3),
                            border: InputBorder.none,
                            isDense: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          _SmallBtn(label: context.t('text.clear'), primary: false, p: p, onTap: () => setState(() { _controller.clear(); _result = ''; _saved = false; })),
                          const SizedBox(width: 10),
                          _SmallBtn(
                            label: _busy ? context.t('mt.translating') : context.t('text.go'),
                            // 两种文案都占位定宽，避免「翻译 → 翻译中…」把左边的
                            // 「清空」挤得来回跳（真机反馈的整行抖动）。
                            alsoFit: _busy ? context.t('text.go') : context.t('mt.translating'),
                            primary: true,
                            p: p,
                            onTap: _busy ? () {} : _translate,
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      // .text-out min-height 96 radius 18
                      Container(
                        width: double.infinity,
                        constraints: const BoxConstraints(minHeight: 96),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: p.panel2,
                          border: KunjingAiTheme.config.value.hairlineBorder
                              ? Border.all(color: p.line)
                              : null,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: _result.isEmpty
                            ? Text(context.t('text.empty'), style: TextStyle(fontSize: 13, color: p.t3))
                            : Row(
                                children: [
                                  Expanded(child: Text(_result, style: TextStyle(fontSize: 15, height: 1.6, color: p.t1))),
                                  const SizedBox(width: 12),
                                  // 播报中换成跳动波形，和听译/面对面页的气泡保持一致：
                                  // 之前这里是个死图标，点了没有任何回馈，用户以为没播。
                                  AnimatedBuilder(
                                    animation: Listenable.merge([
                                      TtsService.instance.speaking,
                                      TtsService.instance.preparing,
                                    ]),
                                    builder: (context, _) {
                                      final playing = TtsService.matches(
                                        TtsService.instance.speaking.value,
                                        text: _result,
                                      );
                                      final preparing = TtsService.matches(
                                        TtsService.instance.preparing.value,
                                        text: _result,
                                      );
                                      return SpeakCircle(
                                        size: 36,
                                        iconSize: 18,
                                        playing: playing,
                                        preparing: preparing,
                                        p: p,
                                        onTap: playing || preparing
                                            ? null
                                            : () {
                                                // 不 await：合成要 1~2s，界面不能卡在这儿。
                                                speakText(
                                                  context,
                                                  _result,
                                                  lang: AppScope.of(context)
                                                      .langPair(AppRoutes.text)
                                                      .$2,
                                                );
                                              },
                                      );
                                    },
                                  ),
                                ],
                              ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          _SmallBtn(label: context.t('text.copy'), primary: false, p: p, onTap: () async {
                            if (_result.isEmpty) {
                              showProtoToast(context, context.t('text.emptyCopy'));
                              return;
                            }
                            // 之前这里只弹了个「已复制」的提示，根本没写剪贴板 ——
                            // 用户粘出来是空的。现在真写，写失败就如实说失败。
                            try {
                              await Clipboard.setData(ClipboardData(text: _result));
                              if (!context.mounted) return;
                              showProtoToast(context, context.t('toast.copied'));
                            } catch (_) {
                              if (!context.mounted) return;
                              showProtoToast(context, context.t('toast.copyFail'));
                            }
                          }),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SmallBtn extends StatelessWidget {
  final String label;

  /// 与 [label] 一起决定按钮宽度（两者取较宽）。
  ///
  /// 用途只有一个：主按钮在「翻译 ⇄ 翻译中…」之间切换时，文案一变长，
  /// 按钮就跟着变宽，而它靠右对齐，于是左边的「清空」被推着来回跳 ——
  /// 真机上看着像整行在抖。把两种文案都放进去、只让非当前的那个不可见，
  /// 宽度就等于两者中较宽者，切换时纹丝不动。
  final String? alsoFit;

  final bool primary;
  final Palette p;
  final VoidCallback onTap;

  const _SmallBtn({
    required this.label,
    required this.primary,
    required this.p,
    required this.onTap,
    this.alsoFit,
  });

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: primary ? p.onAccent : p.t1,
    );
    Widget text(String s) => Text(s, style: style);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: primary ? p.accent : Tokens.white06,
          border: primary || !KunjingAiTheme.config.value.hairlineBorder
              ? null
              : Border.all(color: p.line2),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (alsoFit != null && alsoFit != label)
              Visibility(
                visible: false,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: text(alsoFit!),
              ),
            text(label),
          ],
        ),
      ),
    );
  }
}
