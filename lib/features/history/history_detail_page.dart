import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/speak_action.dart';
import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../engine/tts/tts_service.dart';
import '../history/history_page.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import '../shared/shot_overlay.dart';

/// 高保真原型 s-history-detail：语种栏 + 原文/译文详情卡 + 元信息，1:1 还原。
class HistoryDetailPage extends StatelessWidget {
  const HistoryDetailPage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final entry = AppScope.of(context).selectedHistory;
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
    final tgtLang = entry?.tgtLang ?? 'en';
    final srcLang = entry?.srcLang ?? 'zh';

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
            ProtoTopNav(title: context.t('hist.detail'), routeName: AppRoutes.history),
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
                            text: Languages.label(entry?.srcLang ?? 'zh',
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
                            text: Languages.label(entry?.tgtLang ?? 'en',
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
                final playing = text.isNotEmpty && TtsService.instance.speaking.value == text;
                final preparing = text.isNotEmpty && TtsService.instance.preparing.value == text;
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
    return ValueListenableBuilder<String?>(
      valueListenable: TtsService.instance.speaking,
      builder: (context, speakingText, _) {
        final playing = l.mt.isNotEmpty && speakingText == l.mt;
        const dotSize = 36.0;
        final dot = SpeakCircle(
          size: dotSize,
          iconSize: 18,
          playing: playing,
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
              // 正在念这句时不给手势，避免自己打断自己。
              final canTap = l.mt.isNotEmpty && !playing;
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
/// 图框按原型 `.cam-cmp-photo`：`aspect-ratio:4/3` + `object-fit:cover`、
/// 圆角 18、1px 描边、深底 `#171512`；标签 `.cam-cmp-label` 13px / t3 / 下边距 6。
///
/// 胶囊用原型的**固定相对位置**（原文 `top:24%` 居中、译文 `bottom:20%; right:12%`）：
/// 固定 4:3 再叠 `cover` 会裁掉画面，OCR 的归一化包围盒已无法直接映射；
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

    return Padding(
      // 原型 .cam-cmp{margin-top:4px}
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _item(
            label: context.t('camera.before'),
            child: before != null
                ? SizedBox.expand(child: Image.file(before, fit: BoxFit.cover))
                : const SizedBox.expand(),
          ),
          // 原型 .cam-cmp{gap:16px}
          const SizedBox(height: 16),
          _item(
            label: context.t('camera.after'),
            child: after != null
                // 原地替换已经把译文烧进图片：直接展示，不再叠胶囊。
                ? SizedBox.expand(child: Image.file(after, fit: BoxFit.cover))
                : LayoutBuilder(
                    builder: (context, c) {
                      final w = c.maxWidth, h = c.maxHeight;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          if (before != null) Image.file(before, fit: BoxFit.cover),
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
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _item({required String label, required Widget child}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          // .cam-cmp-label{margin:0 2px 6px}
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 6),
          child: Text(label, style: TextStyle(fontSize: 13, color: p.t3)),
        ),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: const Color(0xFF171512), // .cam-cmp-photo background
            border: Border.all(color: p.line),
            borderRadius: BorderRadius.circular(18),
          ),
          clipBehavior: Clip.antiAlias,
          child: AspectRatio(aspectRatio: 4 / 3, child: child),
        ),
      ],
    );
  }
}
