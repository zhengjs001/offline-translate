import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/speak_action.dart';
import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/screen_awake.dart';
import '../../engine/tts/tts_service.dart';
import '../history/history_page.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import '../shared/shot_overlay.dart';

/// 高保真原型 s-history-detail：语种栏 + 原文/译文详情卡 + 元信息，1:1 还原。
class HistoryDetailPage extends StatefulWidget {
  const HistoryDetailPage({super.key});

  @override
  State<HistoryDetailPage> createState() => _HistoryDetailPageState();
}

class _HistoryDetailPageState extends State<HistoryDetailPage> {
  /// 要展示的记录快照。
  ///
  /// 不每帧现读 [AppState.selectedHistory]：删除那条记录时它会被清空，而本页
  /// 此刻还在退出动画里继续重建 —— 现读就会在最后几帧闪出原型 demo 文案
  /// （「你好，很高兴认识你。」）。缓存最后一次非空值，页面就能平稳退场。
  HistoryEntry? _entry;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final cur = AppScope.of(context).selectedHistory;
    if (cur != null) _entry = cur;
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final entry = _entry;
    final src = entry?.src ?? '你好，很高兴认识你。';
    final mt = entry?.mt ?? 'Hello, nice to meet you.';
    final source = HistoryPage.localizeHistory(entry?.type ?? '同声听译', context);
    final metaParts = HistoryPage.localizeHistory(entry?.meta ?? '3 句 · 12:30', context).split(' · ');
    // 原型 .detail-meta 用 it.count（纯数字），历史列表的 meta 是「3 句 / 3 sentences」。
    // 取数字部分，否则会显示成「句数 3 句」。
    final rawCount = metaParts.isNotEmpty ? metaParts[0] : '3 句';
    final sentenceCount = RegExp(r'\d+').firstMatch(rawCount)?.group(0) ?? rawCount;
    final time = metaParts.length > 1 ? metaParts[1] : '12:30';

    // 原型 renderHistoryDetail() 按记录类型分形态：
    //   listen → `.bub-wrap` 逐条气泡（原文上、译文下、右侧喇叭）
    //   face   → `.face` 左右对话行
    //   camera → `camCompareHTML`，只有「拍照前 / 拍照后」两张大图，**不渲染双卡**
    //   text   → `.detail-card` 原文/译文双卡
    // 之前四种类型全走双卡，同声听译和面对面的记录打开后跟原型差得很远。
    final isCamera = entry?.type == '拍照翻译';
    // 面对面是双向对话，语种栏用双箭头（其余类型单向）。
    final isFace = entry?.type == '面对面';
    final hasShot = entry != null && (_shotFile(entry) != null || _renderedFile(entry) != null);
    final lines = entry?.effectiveLines ?? const <HistoryLine>[];
    // 语言对以记录为准；旧记录没存（等于默认 zh→en）就从 summary 反解一次。
    final pair = _pairOfEntry(entry);
    final tgtLang = pair.$2;
    final srcLang = pair.$1;

    final e = entry;
    final Widget body;
    if (e != null && isCamera && hasShot) {
      body = _ShotCompare(entry: e, p: p);
    } else if (e != null && e.type == '同声听译' && lines.isNotEmpty) {
      body = _BubbleList(lines: lines, srcLang: srcLang, tgtLang: tgtLang, p: p);
    } else if (e != null && e.type == '面对面' && lines.isNotEmpty) {
      body = _FaceList(lines: lines, srcLang: srcLang, tgtLang: tgtLang, p: p);
    } else {
      body = Column(
        children: [
          _DetailCard(label: context.t('hist.srcLabel'), text: src, lang: srcLang, p: p),
          _DetailCard(label: context.t('hist.mtLabel'), text: mt, lang: tgtLang, isMt: true, p: p),
        ],
      );
    }

    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(
              title: context.t('hist.detail'),
              from: AppRoutes.historyDetail,
              // 只有真实记录才给删除：entry 为空时页面显示的是原型 demo 文案，
              // 那一份没有可删的东西。
              trailing: e == null ? null : _DeleteButton(onTap: () => _deleteEntry(context, e)),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  children: [
                    // 原型 .lang-bar{padding:14px 0 18px}：胶囊上方 14，下方 18，
                    // 再加 .detail-card{margin-top:12} 才是第一张卡的位置。
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          // 语种栏按**记录自身**的语言对展示（原型 it.pair），
                          // 不能读当前页面的选择：用户可能早就换成别的语种了。
                          _Pill(
                            text: Languages.label(srcLang,
                                isEn: AppStrings.of(context).isEn),
                            p: p,
                          ),
                          const SizedBox(width: 16),
                          // 记录详情只是「展示这条记录当时的语言对」，不能反向切换。
                          // 所以除面对面外都用单向箭头（双向会暗示可点、点不动）；
                          // 面对面本身是双向对话，用双箭头才如实。
                          ProtoIconWidget(isFace ? 'swap' : 'arrowR', size: 20, color: p.t2),
                          const SizedBox(width: 16),
                          _Pill(
                            text: Languages.label(tgtLang,
                                isEn: AppStrings.of(context).isEn),
                            p: p,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    // 相机记录：只给「拍照前 / 拍照后」，不叠双卡（对齐原型）。
                    // 非相机记录、或拍照图已被清理：仍走原文/译文双卡形态。
                    body,
                    const SizedBox(height: 14),
                    // 原型 .detail-meta 是 flex 左对齐（padding:0 2px）。
                    // Column 默认 crossAxisAlignment.center 会把自适应宽度的 Wrap 居中，
                    // 必须显式撑满宽度才能贴左。
                    SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: Wrap(
                          spacing: 14,
                          runSpacing: 6,
                          children: [
                            _Meta(label: context.t('hist.metaSource'), value: source, p: p),
                            _Meta(label: context.t('hist.metaTime'), value: time, p: p),
                            // 原型：`(it.type!=='camera' ? 句数 : '')`，相机记录不显示句数。
                            if (!isCamera)
                              _Meta(label: context.t('hist.metaCount'), value: sentenceCount, p: p),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 28),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 删除当前这条记录：先确认 → 停播 → 删记录 → 回列表。
///
/// 顺序不能换：
/// - 先弹确认再停播：用户点「取消」时正在念的那句不该被打断。
/// - 先删再导航：本页渲染的是自己的记录快照（_entry），删完这一帧还是正常内容；
///   反过来先导航，退出动画里的最后几帧会按「读不到记录」渲染原型 demo 文案。
/// - 不能 await [AppNav.go]：它内部 `await pushReplacementNamed`，那个 Future
///   要等目标页**被 pop** 才完成 —— await 它等于永远不返回，删除也永远轮不到。
Future<void> _deleteEntry(BuildContext context, HistoryEntry e) async {
  final ok = await showDeleteHistoryDialog(context);
  if (!ok || !context.mounted) return;
  final state = AppScope.of(context);
  unawaited(TtsService.instance.stop());
  state.removeHistory(e.key);
  if (!context.mounted) return;
  unawaited(AppNav.go(context, AppRoutes.history, replacement: true));
}

/// 顶部栏右侧的删除按钮，尺寸/描边与左侧返回按钮完全一致。
class _DeleteButton extends StatelessWidget {
  final VoidCallback onTap;
  const _DeleteButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Semantics(
      button: true,
      label: context.t('hist.delete'),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: Tokens.white05,
            border: Border.all(color: p.line),
            borderRadius: BorderRadius.circular(10),
          ),
          child: ProtoIconWidget('trash', size: 18, color: Tokens.danger),
        ),
      ),
    );
  }
}

/// 记录自己的语言对。
///
/// 4027 及更早的拍照/文字记录在保存时**没写** `srcLang/tgtLang`，于是落到
/// `HistoryEntry` 的默认值 zh→en。用户把 English 翻成中文，列表读 summary
/// 显示「English→中文」（对），详情读这两个字段显示「中文→English」（错）。
/// 新记录已修好写入侧；这里对旧记录从 summary 的「A→B」反解一次兜底。
(String, String) _pairOfEntry(HistoryEntry? e) {
  if (e == null) return ('zh', 'en');
  final stored = (e.srcLang, e.tgtLang);
  // 存过非默认值就是新记录，字段可信。
  if (stored != ('zh', 'en')) return stored;
  final parsed = _pairFromSummary(e.summary);
  return parsed ?? stored;
}

/// 从「拍照翻译 · English→中文」这类 summary 里读回语言对，读不出返回 null。
(String, String)? _pairFromSummary(String summary) {
  final sep = summary.contains('→')
      ? '→'
      : (summary.contains('⇄') ? '⇄' : null);
  if (sep == null) return null;
  final parts = summary.split(sep);
  if (parts.length != 2) return null;
  // 左边带「类型 · 」前缀，只取语言名。
  final left = parts[0].contains(' · ') ? parts[0].split(' · ').last : parts[0];
  final a = Languages.codeOfLabel(left);
  final b = Languages.codeOfLabel(parts[1]);
  if (a == null || b == null || a == b) return null;
  return (a, b);
}

class _Pill extends StatelessWidget {
  final String text;
  final Palette p;
  const _Pill({required this.text, required this.p});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: p.panel2,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Text(text, style: TextStyle(fontSize: 14, color: p.t1)),
    );
  }
}

/// 原型 .detail-meta：label 用 t3，b 值用 t2 / w500。
class _Meta extends StatelessWidget {
  final String label, value;
  final Palette p;
  const _Meta({required this.label, required this.value, required this.p});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: p.t3)),
        Text(value, style: TextStyle(fontSize: 11.5, color: p.t2, fontWeight: FontWeight.w500)),
      ],
    );
  }
}

class _DetailCard extends StatelessWidget {
  final String label, text;
  final bool isMt;

  /// 这段文字的语言（原文用记录的语言对，不能读当前页面的选择）。
  /// 旧实现调 `speakText(context, text)` 没带 lang，播报会退回默认语种。
  final String lang;
  final Palette p;
  const _DetailCard({
    required this.label,
    required this.text,
    required this.lang,
    this.isMt = false,
    required this.p,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(label, style: TextStyle(fontSize: 11, color: p.t3)),
            const Spacer(),
            // 与其他页面的喇叭**完全同一套**：浅 accent 圆底 + accent 图标，
            // 合成中转圈、出声换波形。这张卡片之前是灰底小方块（panel2 + t2），
            // 单看还行，跟文字页/气泡并排就是「搞特殊」。
            AnimatedBuilder(
              animation: Listenable.merge([
                TtsService.instance.speaking,
                TtsService.instance.preparing,
              ]),
              builder: (context, _) {
                final playing = TtsService.matches(
                  TtsService.instance.speaking.value,
                  text: text,
                );
                final preparing = TtsService.matches(
                  TtsService.instance.preparing.value,
                  text: text,
                );
                return SpeakCircle(
                  // 与文字页那颗**同尺寸**（36 / 图标 18）：之前这里是 32 的灰方块，
                  // 单看没毛病，但和别处并排就是两种东西。
                  size: 36,
                  iconSize: 18,
                  playing: playing,
                  preparing: preparing,
                  p: p,
                  onTap: text.isEmpty ? null : () => speakText(context, text, lang: lang),
                );
              },
            ),
          ]),
          const SizedBox(height: 8),
          Text(text, style: TextStyle(fontSize: 14.5, height: 1.6, color: isMt ? p.t2 : p.t1)),
        ],
      ),
    );
  }
}

/// 同声听译记录：逐条气泡，样式与听译页 `.bubble` 完全一致（原文上 / 译文下 / 右侧喇叭）。
///
/// 原型 `renderHistoryDetail()` 里 `it.type==='listen'` 走的就是 `bub-wrap`
/// + `bubbleHTML()`，不是两张 `.detail-card`。间距按原型：
/// `.bub-wrap{gap:14px; margin-top:16px}`。
class _BubbleList extends StatelessWidget {
  final List<HistoryLine> lines;
  final String srcLang;
  final String tgtLang;
  final Palette p;
  const _BubbleList({
    required this.lines,
    required this.srcLang,
    required this.tgtLang,
    required this.p,
  });

  @override
  Widget build(BuildContext context) {
    // width:double.infinity：外层 Column 是默认居中对齐，不撑满的话每条气泡
    // 会收缩到文本宽度再居中，跟听译页的满宽气泡完全不是一个观感。
    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Column(
          children: [
            for (var i = 0; i < lines.length; i++) ...[
              if (i > 0) const SizedBox(height: 14),
              ChatBubble(
                src: lines[i].src,
                mt: lines[i].mt,
                // 播译文：用户要听的是对方能听懂的那一句。
                onSpeak: lines[i].mt.isEmpty
                    ? null
                    : () => speakText(
                        context,
                        lines[i].mt,
                        lang: lines[i].langOf(srcLang: srcLang, tgtLang: tgtLang),
                      ),
                // 回看场景整块可点（见 ChatBubble.tapAnywhere 注释）：
                // 用户反馈「这个地方不太容易点到」，只放大圆点热区还不够，
                // 手指落点普遍在译文文字上，直接整条气泡都能播报。
                tapAnywhere: true,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 面对面记录：左右分侧对话行，对应原型 `renderHistoryDetail()` 的 `face` 分支
/// （`faceRowHTML()`）。`.face{gap:18px; margin-top:8px}`，`.face-row{max-width:82%}`。
class _FaceList extends StatelessWidget {
  final List<HistoryLine> lines;
  final String srcLang;
  final String tgtLang;
  final Palette p;
  const _FaceList({
    required this.lines,
    required this.srcLang,
    required this.tgtLang,
    required this.p,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          // 必须撑满宽度：Column 默认 crossAxisAlignment.center 会把每行
          // 收缩到内容宽度再居中，右侧行的 mainAxisAlignment.end 就失效了。
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < lines.length; i++) ...[
              if (i > 0) const SizedBox(height: 18),
              _row(context, lines[i]),
            ],
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, HistoryLine l) {
    // 必须同时听 speaking 和 preparing 两个状态。
    //
    // 之前只挂了 speaking：点下去到出声之前（合成要几百毫秒到数秒）按钮完全
    // 没反应，用户以为没点到、再点一次。同声听译/文字/面对面那几个页面都是
    // 两态合并监听的，只有这里漏了，观感就变成「点它不转圈」。
    return AnimatedBuilder(
      animation: Listenable.merge([
        TtsService.instance.speaking,
        TtsService.instance.preparing,
      ]),
      builder: (context, _) {
        final playing = TtsService.matches(
          TtsService.instance.speaking.value,
          text: l.mt,
        );
        final preparing = TtsService.matches(
          TtsService.instance.preparing.value,
          text: l.mt,
        );
        const dotSize = 36.0;
        final dot = SpeakCircle(
          size: dotSize,
          iconSize: 18,
          playing: playing,
          preparing: preparing,
          p: p,
          // 右侧那行的译文是源语：按侧别取语言，否则中文配英文音素表 = 空。
          onTap: () => speakText(
            context,
            l.mt,
            lang: l.langOf(srcLang: srcLang, tgtLang: tgtLang),
          ),
        );
        // 显式撑满宽度再靠 mainAxisAlignment 定位左右侧：
        // 只写 Row 会被外层 Column 收缩到内容宽度，end 就失效了。
        return SizedBox(
          width: double.infinity,
          child: LayoutBuilder(
            builder: (context, box) {
              // 气泡上限要按**热区**尺寸扣，不能按视觉尺寸：圆点视觉 36、
              // 热区 48，按 36 算会多出 12px，300 + 10 + 48 就超出可用宽度
              // 直接溢出了（面对面详情的 RenderFlex overflow 就是这么来的）。
              final bubbleMax = math.min(300.0, box.maxWidth - SpeakCircle.hitSizeOf(dotSize) - 10);
              final bubble = Container(
                // 原型 `.face-row{max-width:82%}`：390 宽的屏上约 300dp。
                constraints: BoxConstraints(maxWidth: bubbleMax),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: p.card,
                  border: Border.all(color: p.line),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l.src, style: TextStyle(fontSize: 14, height: 1.5, color: p.t1)),
                    const SizedBox(height: 5),
                    Text(l.mt, style: TextStyle(fontSize: 12.5, height: 1.45, color: p.t2)),
                  ],
                ),
              );
              // 跟气泡模式一致：回看场景整块可点播报（见 ChatBubble.tapAnywhere）。
              // 正在念 / 正在合成这句时都不给手势，避免自己打断自己、
              // 也避免合成期重复点出一句排队。
              final canTap = l.mt.isNotEmpty && !(playing || preparing);
              final bubbleTap = canTap
                  ? GestureDetector(
                      // 右侧那行的译文是源语：按侧别取语言，否则中文配英文音素表 = 空。
                      onTap: () => speakText(
                        context,
                        l.mt,
                        lang: l.langOf(srcLang: srcLang, tgtLang: tgtLang),
                      ),
                      behavior: HitTestBehavior.opaque,
                      child: bubble,
                    )
                  : bubble;
              return Row(
                mainAxisAlignment: l.right ? MainAxisAlignment.end : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!l.right) ...[dot, const SizedBox(width: 10)],
                  bubbleTap,
                  if (l.right) ...[const SizedBox(width: 10), dot],
                ],
              );
            },
          ),
        );
      },
    );
  }
}

/// 取拍照原图文件；没有路径或文件已被清理时返回 null。
File? _shotFile(HistoryEntry e) {
  final path = e.imagePath;
  if (path == null || path.isEmpty) return null;
  final f = File(path);
  return f.existsSync() ? f : null;
}

/// 取译文原地替换后的图片；老存档没有时返回 null，回退胶囊重建。
File? _renderedFile(HistoryEntry e) {
  final path = e.renderedPath;
  if (path == null || path.isEmpty) return null;
  final f = File(path);
  return f.existsSync() ? f : null;
}

/// 「拍照前 / 拍照后」上下对比，严格对齐原型 `.cam-cmp`。
///
/// 原型是**单列堆叠**（`flex-direction:column; gap:16px`），两张图各自全宽。
/// 之前做成左右各占一半，每张图只剩约 150dp 宽，图里的小字完全看不清 ——
/// 这就是「和原型相差太大」最直观的地方。
///
/// 图框按原型 `.cam-cmp-photo`：圆角 18、1px 描边、深底 `#171512`；
/// 标签 `.cam-cmp-label` 13px / t3 / 下边距 6。
///
/// **比例取图片自身的真实宽高比**，不再写死 `4/3` + `cover`。写死那版在
/// 相机出图不是精确 4:3（实测约 4:3.2）时，`cover` 会把上下各裁掉一条，
/// 画面最上面那行字首当其冲 —— 原图和译图顶部都会被切掉半行。详情页是
/// 回看场景，宁可整图高一点、也不能把内容裁掉。
///
/// 胶囊用原型的**固定相对位置**（原文 `top:24%` 居中、译文 `bottom:20%; right:12%`）：
/// 没有译文图时只有原图可依，OCR 的归一化包围盒已无法直接映射；
/// 详情页是回顾场景，两处固定位足以表达「这里被翻译过」。
class _ShotCompare extends StatelessWidget {
  final HistoryEntry entry;
  final Palette p;

  const _ShotCompare({required this.entry, required this.p});

  @override
  Widget build(BuildContext context) {
    final before = _shotFile(entry);
    final after = _renderedFile(entry);
    final src = entry.src;
    final mt = entry.mt;
    // 两张图同源，比例一致；原图缺失时退回译图，都没有就按 4:3 占位。
    final ratioFile = before ?? after;

    return Padding(
      // 原型 .cam-cmp{margin-top:4px}
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _item(
            label: context.t('camera.before'),
            ratioFile: ratioFile,
            child: before == null
                ? const SizedBox.expand()
                : Image.file(before, fit: BoxFit.cover),
          ),
          // 原型 .cam-cmp{gap:16px}
          const SizedBox(height: 16),
          _item(
            label: context.t('camera.after'),
            ratioFile: after ?? ratioFile,
            child: after != null
                // 原地替换已经把译文烧进图片：直接展示，不再叠胶囊。
                ? Image.file(after, fit: BoxFit.cover)
                : (before != null
                    ? Image.file(before, fit: BoxFit.cover)
                    : const SizedBox.expand()),
            overlay: after != null || before == null
                ? null
                : (w, h) => [
                      if (src.isNotEmpty)
                        Positioned(
                          top: h * 0.24,
                          left: 0,
                          right: 0,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [ShotPill(text: src)],
                          ),
                        ),
                      if (mt.isNotEmpty)
                        Positioned(
                          bottom: h * 0.20,
                          right: w * 0.12,
                          child: ShotPill(text: mt),
                        ),
                    ],
          ),
        ],
      ),
    );
  }

  Widget _item({
    required String label,
    required Widget child,
    File? ratioFile,
    List<Widget> Function(double w, double h)? overlay,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          // .cam-cmp-label{margin:0 2px 6px}
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 6),
          child: Text(label, style: TextStyle(fontSize: 13, color: p.t3)),
        ),
        _PhotoFrame(
          file: ratioFile,
          p: p,
          knownW: entry.imageW,
          knownH: entry.imageH,
          overlay: overlay,
          child: child,
        ),
      ],
    );
  }
}

/// 按图片真实宽高比撑开的图框。
///
/// 比例优先取存档里记下的 `imageW/imageH`（同步、无需解码，打开即正确）；
/// 老存档没有这两个字段时才去 `ImageStream` 取实际尺寸（走 `ImageCache`，
/// 不会二次解码）。两者都拿不到之前用 4:3 占位。
class _PhotoFrame extends StatefulWidget {
  final File? file;
  final Palette p;
  final Widget child;
  final int knownW, knownH;
  final List<Widget> Function(double w, double h)? overlay;

  const _PhotoFrame({
    required this.file,
    required this.p,
    required this.child,
    this.knownW = 0,
    this.knownH = 0,
    this.overlay,
  });

  @override
  State<_PhotoFrame> createState() => _PhotoFrameState();
}

class _PhotoFrameState extends State<_PhotoFrame> {
  static const double _fallbackRatio = 4 / 3;

  double _ratio = _fallbackRatio;
  ImageStream? _stream;
  ImageStreamListener? _listener;

  /// 存档里记下的尺寸优先，且可信（与显示走同一条解码路径，含 EXIF 方向）。
  double? get _knownRatio =>
      (widget.knownW > 0 && widget.knownH > 0) ? widget.knownW / widget.knownH : null;

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮（引用计数，见 ScreenAwake）。
    unawaited(ScreenAwake.hold());
    _ratio = _knownRatio ?? _fallbackRatio;
    _resolve();
  }

  @override
  void didUpdateWidget(covariant _PhotoFrame old) {
    super.didUpdateWidget(old);
    if (old.file?.path != widget.file?.path ||
        old.knownW != widget.knownW ||
        old.knownH != widget.knownH) {
      _detach();
      _ratio = _knownRatio ?? _fallbackRatio;
      _resolve();
    }
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对。
    unawaited(ScreenAwake.release());
    _detach();
    super.dispose();
  }

  void _detach() {
    final s = _stream, l = _listener;
    if (s != null && l != null) s.removeListener(l);
    _stream = null;
    _listener = null;
  }

  void _resolve() {
    // 存档已有尺寸就不必再解码一遍。
    if (_knownRatio != null) return;
    final file = widget.file;
    if (file == null) return;
    final listener = ImageStreamListener(
      (info, _) {
        final img = info.image;
        final w = img.width, h = img.height;
        if (!mounted || w <= 0 || h <= 0) return;
        final r = w / h;
        // 同一张图会推多次（缓存命中 / 解码完成），比例没变就别重建。
        if ((r - _ratio).abs() < 0.001) return;
        setState(() => _ratio = r);
      },
      // 文件被删 / 解码失败：保持 4:3 占位，图片区域显示深底，不崩。
      onError: (_, _) {},
    );
    final stream = FileImage(file).resolve(ImageConfiguration.empty);
    stream.addListener(listener);
    _stream = stream;
    _listener = listener;
  }

  @override
  Widget build(BuildContext context) {
    final overlay = widget.overlay;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF171512), // .cam-cmp-photo background
        border: Border.all(color: widget.p.line),
        borderRadius: BorderRadius.circular(18),
      ),
      clipBehavior: Clip.antiAlias,
      child: AspectRatio(
        aspectRatio: _ratio,
        child: overlay == null
            ? widget.child
            : LayoutBuilder(
                builder: (context, c) => Stack(
                  fit: StackFit.expand,
                  children: [
                    widget.child,
                    ...overlay(c.maxWidth, c.maxHeight),
                  ],
                ),
              ),
      ),
    );
  }
}
