import 'package:flutter/material.dart';

import '../../api/kunjingai_config.dart';
import '../../api/kunjingai_theme.dart';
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
    final animate = KunjingAiTheme.config.value.dialogAnimation;
    // 进出场都跟着路由动画走：showProtoDialog 的 animation 进场 0→1、退场 1→0，
    // 所以遮罩与卡片在打开和关闭两个方向都有动画。
    final routeAnim = animate ? ModalRoute.of(context)?.animation : null;

    final style = KunjingAiTheme.config.value.dialogStyle;
    final Widget card = style == KunjingAiDialogStyle.minimal
        ? _minimalCard(context, p)
        : GestureDetector(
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
          );

    void dismiss() {
      final a = onMaskTap ?? onCancel ?? () => Navigator.of(context).pop();
      a();
    }

    if (routeAnim == null) {
      return GestureDetector(
        onTap: dismiss,
        behavior: HitTestBehavior.opaque,
        child: Container(
          color: const Color(0x9E000000), // rgba(0,0,0,.62)
          alignment: Alignment.center,
          padding: const EdgeInsets.all(30),
          child: card,
        ),
      );
    }

    return AnimatedBuilder(
      animation: routeAnim,
      builder: (context, _) {
        final t = routeAnim.value.clamp(0.0, 1.0);
        return GestureDetector(
          onTap: dismiss,
          behavior: HitTestBehavior.opaque,
          child: Container(
            color: Color(0x9E000000).withValues(alpha: 0.62 * t),
            alignment: Alignment.center,
            padding: const EdgeInsets.all(30),
            child: Transform.scale(
              scale: 0.88 + 0.12 * Curves.easeOutBack.transform(t),
              child: Opacity(
                key: const Key('proto-dialog-animated-card'),
                opacity: t,
                child: card,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _minimalCard(BuildContext context, Palette p) {
  return GestureDetector(
    onTap: () {},
    child: Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF161616),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  title,
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600, color: p.t1),
                ),
                // 按产品要求：minimal 样式不渲染 subtitle（无小字）。
                const SizedBox(height: 48),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (showCancel) ...[
                      _DlgTextBtn(
                        label: cancelText ?? context.t('commonCancel'),
                        color: p.accent,
                        onTap: onCancel ?? () => Navigator.of(context).pop(),
                      ),
                      const SizedBox(width: 20),
                    ],
                    _DlgTextBtn(
                      label: okText,
                      color: p.accent,
                      onTap: onOk,
                    ),
                  ],
                ),
              ],
            ),
          ),
          Positioned(
            top: 10,
            right: 10,
            child: Semantics(
              button: true,
              label: context.t('commonClose'),
              child: GestureDetector(
                key: const Key('proto-dialog-close'),
                behavior: HitTestBehavior.opaque,
                onTap: onCancel ?? () => Navigator.of(context).pop(),
                child: Container(
                  width: 26,
                  height: 26,
                  decoration: const BoxDecoration(
                    color: Color(0xFF8E8E8E),
                    shape: BoxShape.circle,
                  ),
                  child: Center(
                    child: ProtoIconWidget('x', size: 14, color: const Color(0xFF161616)),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

}

/// 统一的弹窗路由：把进出场动画交给路由 [ModalRoute.animation] 驱动。
///
/// 为什么不用 `showDialog`：它的 `DialogRoute` 默认只有 150ms 淡入、无缩放，
/// 且 `transitionBuilder` 无法自定义；这里用 `showGeneralDialog` 自定义时长，
/// 由 [ProtoDialog] 按 `dialogAnimation` 开关决定遮罩与卡片是否做进出场动画。
/// 开关默认关闭，其它客户皮肤行为与原来完全一致。
Future<T?> showProtoDialog<T extends Object?>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierColor: Colors.transparent,
    barrierDismissible: false, // 遮罩点击由 ProtoDialog 自己处理（含 onMaskTap 语义）
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (ctx, _, __) => Material(
      color: Colors.transparent,
      child: builder(ctx),
    ),
    // 不在这里叠 FadeTransition：遮罩和卡片由 ProtoDialog 分别驱动，
    // 避免整块遮罩跟着缩放。
    transitionBuilder: (_, __, ___, child) => child,
  );
}

/// minimal 样式的纯文字按钮：无底色、无描边，仅主色文字。
class _DlgTextBtn extends StatelessWidget {
  const _DlgTextBtn({required this.label, required this.color, required this.onTap});

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Text(
          label,
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: color),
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
          // 弹窗按钮统一全圆胶囊（产品截图要求）。
          borderRadius: BorderRadius.circular(999),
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

/// 语种选择：底部抽屉（搜索 + 动态计数 + 点选即生效）。
///
/// 全宽停靠底部、顶部圆角 22，从屏幕底部滑入（约 250ms）；不支持下滑关闭，
/// 只能点遮罩 / 选中语种 / 系统返回。高度随内容收缩，最高 72% 屏高（并让开
/// 软键盘）；筛选变少时顶边下移、底边不动，结果列表内部滚动。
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

class _LangPickerState extends State<LangPicker> with SingleTickerProviderStateMixin {
  final _controller = TextEditingController();
  late final AnimationController _anim;
  late final Animation<double> _curve;
  late final Animation<Offset> _slide;

  @override
  void initState() {
    super.initState();
    // 从屏幕底部滑入（约 250ms），遮罩同步淡入。
    _anim = AnimationController(vsync: this, duration: const Duration(milliseconds: 250));
    _curve = CurvedAnimation(parent: _anim, curve: Curves.easeOutCubic);
    _slide = Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero).animate(_curve);
    _anim.forward();
  }

  @override
  void dispose() {
    _anim.dispose();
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

    // 底部抽屉：底边固定（键盘弹起时贴键盘上沿），高度随内容收缩；
    // 最高 72% 屏高，筛选变少时顶边下移、底边不动。
    final media = MediaQuery.of(context);
    final keyboardInset = media.viewInsets.bottom;
    final screenH = media.size.height;
    final topSafe = media.padding.top;
    // 键盘弹起时底部安全区已被键盘占掉，不再额外垫底。
    final bottomPad = keyboardInset > 0 ? 14.0 : media.padding.bottom + 14.0;
    final available = screenH - keyboardInset - topSafe - 12;
    final maxPanelH = screenH * 0.72 < available ? screenH * 0.72 : available;

    return AnimatedBuilder(
      animation: _anim,
      builder: (context, _) {
        final t = _curve.value;
        final scrim = Color.lerp(const Color(0x00000000), const Color(0x9E000000), t)!;
        return GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          behavior: HitTestBehavior.opaque,
          child: Container(
            color: scrim,
            padding: EdgeInsets.only(bottom: keyboardInset),
            alignment: Alignment.bottomCenter,
            child: SlideTransition(
              position: _slide,
              child: GestureDetector(
                onTap: () {},
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxPanelH < 0 ? 0 : maxPanelH),
                  child: Container(
                    key: const Key('lang-picker-card'),
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: p.elevated,
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 顶部把手
                        Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: p.t3.withValues(alpha: 0.45),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                        // 标题居中，两侧装饰线
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 14, 24, 0),
                          child: Row(
                            children: [
                              Expanded(child: Container(height: 1, color: p.line)),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                child: Text(widget.title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: p.t1)),
                              ),
                              Expanded(child: Container(height: 1, color: p.line)),
                            ],
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(countText, style: TextStyle(fontSize: 12, color: p.t3)),
                        const SizedBox(height: 14),
                        // 通栏搜索框：p.panel2 填充，无描边
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(color: p.panel2, borderRadius: BorderRadius.circular(12)),
                            child: Row(
                              children: [
                                ProtoIconWidget('search', size: 16, color: p.t3),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    controller: _controller,
                                    onChanged: (_) => setState(() {}),
                                    style: TextStyle(fontSize: 14, color: p.t1),
                                    decoration: InputDecoration(
                                      hintText: context.t('picker.ph'),
                                      hintStyle: TextStyle(fontSize: 14, color: p.t3),
                                      border: InputBorder.none,
                                      isDense: true,
                                      contentPadding: const EdgeInsets.symmetric(vertical: 12),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Flexible(
                          child: matched.isEmpty
                              ? Padding(
                                  padding: EdgeInsets.only(top: 30, bottom: bottomPad + 16),
                                  child: Text(context.t('picker.empty'), style: TextStyle(fontSize: 13, color: p.t3)),
                                )
                              : ListView.builder(
                                  shrinkWrap: true,
                                  padding: EdgeInsets.only(top: 4, bottom: bottomPad),
                                  itemCount: matched.length,
                                  itemBuilder: (_, i) {
                                    final l = matched[i];
                                    final on = l.code == widget.currentCode;
                                    return GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => widget.onSelected(l),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
                                        child: Row(
                                          children: [
                                            // 选中：t1 加粗；未选：t2 常规
                                            Text(
                                              AppStrings.of(context).isZh ? l.zh : l.en,
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                                                color: on ? p.t1 : p.t2,
                                              ),
                                            ),
                                            if (widget.textOnlyCodes.contains(l.code)) ...[
                                              const SizedBox(width: 8),
                                              Text(context.t('picker.textOnly'), style: TextStyle(fontSize: 11, color: p.t3)),
                                            ],
                                            const Spacer(),
                                            if (on) ProtoIconWidget('check', size: 16, color: p.t1),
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
          ),
        );
      },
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
  return showProtoDialog<String>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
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

/// 语种选择：返回选中语种。滑入动画由 [LangPicker] 内部负责，路由本身不再叠加过渡。
Future<Language?> showLangPicker(
  BuildContext context, {
  required String title,
  required String currentCode,
  List<Language>? languages,
  Set<String> textOnlyCodes = const {},
}) {
  return showGeneralDialog<Language>(
    context: context,
    // 遮罩由 Widget 自身绘制（含淡入），路由层透明，避免双层叠加。
    barrierDismissible: false,
    transitionDuration: Duration.zero,
    pageBuilder: (_, _, _) => Material(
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
  return showProtoDialog<bool>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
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

/// 删除翻译记录的二次确认。
///
/// 视觉与「是否保存记录？」「确定要离开吗？」等返回/离开弹窗完全一致：
/// 同一套 [ProtoDialog]（标题 + 取消/主按钮 + 右上角 X），右侧按钮走
/// primaryBg/primaryFg（追豆蓝底黑字、awei 黑底黄字）。
/// 返回 true 才真删；点遮罩 / 取消 / X 都返回 false。
Future<bool> showDeleteHistoryDialog(BuildContext context) async {
  final ok = await showProtoDialog<bool>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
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
  return showProtoDialog<void>(
    context: context,
    // 遮罩由 Widget 自身绘制，showDialog 路由层透明，避免双层叠加。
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
