import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import 'proto_icon.dart';

/// W4 共享弹窗，1:1 对齐 高保真原型.html 的 .dlg-mask / .sheet-mask 体系。
/// 文案与原型 I18N.zh 逐字一致。

/// 原型 .dlg-mask / .dlg：标题 + 说明 + 按钮，右上角 X 关闭。
/// 产品要求所有弹窗统一去掉顶部图标（icon 参数保留兼容旧调用，不再渲染）。
/// icon / subtitle / cancelText 均可省略（清缓存只有标题+双按钮，全部完成只有单按钮）。
class ProtoDialog extends StatelessWidget {
  /// 旧版顶部图标；产品要求所有弹窗去掉图标后不再渲染，仅保留字段兼容调用方。
  final String? icon;
  final String title;
  final String? subtitle;
  final String? cancelText;
  final bool showCancel;
  final String okText;
  final VoidCallback? onCancel;
  final VoidCallback onOk;
  /// 遮罩点击：默认走 onCancel；保存确认传出 pop(null) 表示放弃离开。
  final VoidCallback? onMaskTap;

  const ProtoDialog({
    super.key,
    this.icon = 'doc',
    required this.title,
    this.subtitle,
    this.cancelText,
    this.showCancel = true,
    required this.okText,
    this.onCancel,
    required this.onOk,
    this.onMaskTap,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return GestureDetector(
      onTap: onMaskTap ?? onCancel ?? () => Navigator.of(context).pop(),
      behavior: HitTestBehavior.opaque,
      child: Container(
        color: const Color(0x9E000000), // rgba(0,0,0,.62)
        alignment: Alignment.center,
        padding: const EdgeInsets.all(30),
        child: GestureDetector(
          onTap: () {},
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: p.elevated,
              border: Border.all(color: p.line),
              borderRadius: BorderRadius.circular(22),
            ),
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 产品要求：所有弹窗去掉顶部图标，右上角加 X 关闭。
                      // 标题两侧留出 X 的宽度，短标题居中不被压到一边。
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 22),
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: p.t1),
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 6),
                        Text(subtitle!, textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, height: 1.6, color: p.t2)),
                      ],
                      // 没有副标题时（保存确认），标题和按钮之间要留够呼吸：
                      // 原来 6 太挤，看起来像按钮粘在标题上。
                      SizedBox(height: subtitle == null ? 14 : 18),
                      Row(
                        children: [
                          if (showCancel) ...[
                            Expanded(child: _DlgBtn(label: cancelText ?? context.t('commonCancel'), primary: false, p: p, onTap: onCancel ?? () => Navigator.of(context).pop())),
                            const SizedBox(width: 10),
                          ],
                          Expanded(child: _DlgBtn(label: okText, primary: true, p: p, onTap: onOk)),
                        ],
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 4,
                  right: 4,
                  child: Semantics(
                    button: true,
                    label: context.t('commonClose'),
                    child: GestureDetector(
                      key: const Key('proto-dialog-close'),
                      behavior: HitTestBehavior.opaque,
                      onTap: onCancel ?? () => Navigator.of(context).pop(),
                      child: SizedBox(
                        width: 40,
                        height: 40,
                        child: Center(
                          // 截图：X 落在浅色圆形底上（panel2/fill），图标用次级字色。
                          child: Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(color: p.panel2, shape: BoxShape.circle),
                            child: Center(child: ProtoIconWidget('x', size: 14, color: p.t2)),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DlgBtn extends StatelessWidget {
  final String label;
  final bool primary;
  final Palette p;
  final VoidCallback onTap;
  const _DlgBtn({required this.label, required this.primary, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    // 所有弹窗（含删除）的右侧主按钮统一走色板 primaryBg/primaryFg
    // （默认 accent/onAccent，追豆蓝底黑字、awei 黑底黄字）。
    // 次按钮底用 panel2（awei 的 fill=#EDEDE3 → 米灰取消键）。
    final bg = primary ? p.primaryBg : p.panel2;
    final fg = primary ? p.primaryFg : p.t1;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 18),
        decoration: BoxDecoration(
          color: bg,
          border: primary ? null : Border.all(color: p.line),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Center(child: Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: fg))),
      ),
    );
  }
}

/// 原型 .sheet-mask / .sheet：底部选择窗，点选项即选中，含取消。
class ProtoSheet extends StatelessWidget {
  final String title;
  final List<(String label, bool selected)> options;
  final ValueChanged<int> onSelected;
  final String? cancelText;

  const ProtoSheet({
    super.key,
    required this.title,
    required this.options,
    required this.onSelected,
    this.cancelText,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      behavior: HitTestBehavior.opaque,
      child: Container(
        color: const Color(0x80000000), // rgba(0,0,0,.5)
        alignment: Alignment.bottomCenter,
        child: GestureDetector(
          onTap: () {},
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.only(left: 16, right: 16, top: 18, bottom: 22),
            decoration: BoxDecoration(color: p.panel, borderRadius: const BorderRadius.vertical(top: Radius.circular(22))),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: p.t1)),
                const SizedBox(height: 6),
                for (var i = 0; i < options.length; i++)
                  GestureDetector(
                    onTap: () => onSelected(i),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 15),
                      // 原型 .sheet-list button:last-child{border-bottom:0}
                      decoration: BoxDecoration(
                        border: i == options.length - 1 ? null : Border(bottom: BorderSide(color: p.line)),
                      ),
                      child: Row(
                        children: [
                          Text(
                            options[i].$1,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: options[i].$2 ? FontWeight.w600 : FontWeight.w400,
                              color: options[i].$2 ? p.accent : p.t1,
                            ),
                          ),
                          const Spacer(),
                          if (options[i].$2) ProtoIconWidget('check', size: 18, color: p.accent),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 14),
                GestureDetector(
                  onTap: () => Navigator.of(context).pop(),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(color: p.elevated, borderRadius: BorderRadius.circular(14)),
                    child: Center(child: Text(cancelText ?? context.t('commonCancel'), style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: p.t1))),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 原型 #langMask：语种选择弹层（搜索 + 动态计数 + 点选即生效）。
class LangPicker extends StatefulWidget {
  final String title;
  final String currentCode;
  final ValueChanged<Language> onSelected;

  /// 可选列表。null = 全量 59 种（文字/拍照翻译）；语音场景传 28 种。
  final List<Language>? languages;

  /// 需要标注「仅文字」的语种码集合；语音场景传 [Languages.voiceTextOnly]。
  final Set<String> textOnlyCodes;

  const LangPicker({
    super.key,
    required this.title,
    required this.currentCode,
    required this.onSelected,
    this.languages,
    this.textOnlyCodes = const {},
  });

  @override
  State<LangPicker> createState() => _LangPickerState();
}

class _LangPickerState extends State<LangPicker> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final all = widget.languages ?? Languages.available();
    final filter = _controller.text.trim().toLowerCase();
    final matched = filter.isEmpty
        ? all
        : all.where((l) => l.zh.toLowerCase().contains(filter) || l.en.toLowerCase().contains(filter) || l.code.contains(filter)).toList();
    final countText = filter.isEmpty
        ? context.t('picker.all', {'tot': '${all.length}'})
        : context.t('picker.match', {'n': '${matched.length}', 'tot': '${all.length}'});

    // 顶边固定，搜索结果变少时卡片只缩短、不换 y：以前用 Alignment.center，
    // 候选从 7 条筛到 1 条时卡片变矮又被居中，顶边当场往下跳，用户会以为
    // 「弹窗 y 轴变了」。底部让开软键盘，结果列表自己滚，不再被键盘盖住。
    const topInset = 88.0;
    final keyboardInset = MediaQuery.of(context).viewInsets.bottom;
    // 标题 + 搜索框 + 卡片上下内边距约 136；列表最多再给 300。
    final maxCardH = (MediaQuery.of(context).size.height -
            topInset -
            keyboardInset -
            16)
        .clamp(180.0, 136.0 + 300.0)
        .toDouble();

    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      behavior: HitTestBehavior.opaque,
      child: Container(
        color: const Color(0x9E000000),
        padding: EdgeInsets.fromLTRB(18, topInset, 18, keyboardInset + 16),
        alignment: Alignment.topCenter,
        child: GestureDetector(
          onTap: () {},
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxCardH),
            child: Container(
              key: const Key('lang-picker-card'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
              decoration: BoxDecoration(color: p.elevated, border: Border.all(color: p.line), borderRadius: BorderRadius.circular(22)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(widget.title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: p.t1)),
                    const SizedBox(width: 10),
                    Text(countText, style: TextStyle(fontSize: 12, color: p.t3)),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(color: p.t3.withValues(alpha: 0.06), border: Border.all(color: p.line), borderRadius: BorderRadius.circular(12)),
                  child: Row(
                    children: [
                      ProtoIconWidget('search', size: 16, color: p.t3),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _controller,
                          onChanged: (_) => setState(() {}),
                          style: TextStyle(fontSize: 13.5, color: p.t1),
                          decoration: InputDecoration(
                            hintText: context.t('picker.ph'),
                            hintStyle: TextStyle(fontSize: 13.5, color: p.t3),
                            border: InputBorder.none,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(vertical: 11),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: matched.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 26),
                          child: Text(context.t('picker.empty'), style: TextStyle(fontSize: 13, color: p.t3)),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          itemCount: matched.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 2),
                          itemBuilder: (_, i) {
                            final l = matched[i];
                            final on = l.code == widget.currentCode;
                            return GestureDetector(
                              onTap: () => widget.onSelected(l),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                                decoration: BoxDecoration(borderRadius: BorderRadius.circular(10)),
                                child: Row(
                                  children: [
                                    Text(AppStrings.of(context).isEn ? l.en : l.zh, style: TextStyle(fontSize: 14, fontWeight: on ? FontWeight.w600 : FontWeight.w400, color: on ? p.accent : p.t1)),
                                    if (widget.textOnlyCodes.contains(l.code)) ...[
                                      const SizedBox(width: 8),
                                      Text(context.t('picker.textOnly'), style: TextStyle(fontSize: 11, color: p.t3)),
                                    ],
                                    const Spacer(),
                                    if (on) ProtoIconWidget('check', size: 13, color: p.accent),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    );
  }
}

/// 显示拦截弹窗，返回 'connect' / 'download' / null（取消）。
Future<String?> showGateDialog(
  BuildContext context, {
  required String icon,
  required String title,
  // 18 号文档起 SDK 内部一律不传副标题（产品要求弹窗只有图标 + 标题 + 按钮）；
  // 仍保留可选参数，客户自己的弹窗要写说明时继续可用。
  String? subtitle,
  required String okText,
  required String result,
}) async {
  return showDialog<String>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
    barrierColor: Colors.transparent,
    builder: (_) => Material(
      // showDialog 的路由无 Material 祖先时，部分 Android 机型会给 Text 套上
      // 平台默认 textAppearance（纯黄下划线/边框），显式 Material + transparent 消除。
      color: Colors.transparent,
      child: ProtoDialog(
        icon: icon,
        title: title,
        subtitle: subtitle,
        okText: okText,
        onCancel: () => Navigator.of(context).pop(),
        onOk: () => Navigator.of(context).pop(result),
      ),
    ),
  );
}

/// 语种选择：返回选中语种。
Future<Language?> showLangPicker(
  BuildContext context, {
  required String title,
  required String currentCode,
  List<Language>? languages,
  Set<String> textOnlyCodes = const {},
}) {
  return showDialog<Language>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
    barrierColor: Colors.transparent,
    builder: (_) => Material(
      color: Colors.transparent,
      child: LangPicker(
        title: title,
        currentCode: currentCode,
        onSelected: (l) => Navigator.of(context).pop(l),
        languages: languages,
        textOnlyCodes: textOnlyCodes,
      ),
    ),
  );
}

/// 未保存确认：true=保存，false=不保存，null=放弃离开。
///
/// 不写副标题：用户实测那句「当前有未保存的翻译内容…」纯属复述标题，
/// 弹窗上多两行小字只会让人多读一遍。标题「是否保存记录？」已经把事说清了。
Future<bool?> showSaveConfirm(BuildContext context) {
  return showDialog<bool>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
    barrierColor: Colors.transparent,
    builder: (ctx) => Material(
      color: Colors.transparent,
      child: ProtoDialog(
        icon: 'doc',
        title: ctx.t('sv.title'),
        cancelText: ctx.t('sv.discard'),
        okText: ctx.t('sv.save'),
        // 原型 L1503：点遮罩 = 放弃离开（null），与「不保存」false 区分。
        onMaskTap: () => Navigator.of(context).pop(null),
        onCancel: () => Navigator.of(context).pop(false),
        onOk: () => Navigator.of(context).pop(true),
      ),
    ),
  );
}

/// 删除历史记录的二次确认。
///
/// 视觉与「是否保存记录？」「确定要离开吗？」等返回/离开弹窗完全一致：
/// 同一套 [ProtoDialog]（标题 + 取消/主按钮 + 右上角 X），右侧按钮走
/// primaryBg/primaryFg（追豆蓝底黑字、awei 黑底黄字）。
/// 返回 true 才真删；点遮罩 / 取消 / X 都返回 false。
Future<bool> showDeleteHistoryDialog(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
    barrierColor: Colors.transparent,
    builder: (ctx) => Material(
      color: Colors.transparent,
      child: ProtoDialog(
        icon: 'trash',
        title: ctx.t('hist.deleteTitle'),
        okText: ctx.t('hist.delete'),
        onMaskTap: () => Navigator.of(context).pop(false),
        onCancel: () => Navigator.of(context).pop(false),
        onOk: () => Navigator.of(context).pop(true),
      ),
    ),
  );
  return ok ?? false;
}

/// 全部下载完成提示层：原型 L1055-1064 只有一个「知道了」，L1827 确认后回首页。
Future<void> showAllDoneDialog(BuildContext context) {
  final navigator = Navigator.of(context);
  return showDialog<void>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
    barrierColor: Colors.transparent,
    builder: (ctx) => Material(
      color: Colors.transparent,
      child: ProtoDialog(
        icon: 'check',
        title: ctx.t('done.title'),
        showCancel: false,
        okText: ctx.t('done.ok'),
        onOk: () {
          // 关弹窗，再退出资源页回到宿主那一层。
          // 原来第二个 pop 是 `AppNav.replace(ctx, AppRoutes.home)` —— 客户壳里
          // 没有 `/s-home`，点「知道了」直接抛「Could not find a generator」。
          navigator.pop();
          if (navigator.canPop()) navigator.pop();
        },
      ),
    ),
  );
}
