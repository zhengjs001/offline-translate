import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../api/kunjingai_theme.dart';
import '../../app/tokens.dart';
import '../../engine/tts/tts_service.dart';
import 'proto_icon.dart';

/// 原型 .sec 区块标题：h2 + 可选标签 + 横线 + 右侧型号灰字。
class SecHeader extends StatelessWidget {
  final String title;
  final String? fixedTag;
  final String? chipTag;
  final String? model;
  /// 原型 .sec 默认 margin:22px 2px 12px；局部覆写时传 0 / 其他值。
  final double? marginTop;
  final double? marginBottom;

  /// 原型 .phone #s-resources .sec .line{display:none}：资源包管理页不画横线。
  final bool showLine;

  /// 原型 .phone .sec h2 默认 13/w600/t2/.03em；白噪音定时面板覆写为 14/w600/t1/0。
  final Color? titleColor;
  final double? titleSize;
  final double titleLetterSpacing;

  const SecHeader({
    super.key,
    required this.title,
    this.fixedTag,
    this.chipTag,
    this.model,
    this.marginTop,
    this.marginBottom,
    this.showLine = true,
    this.titleColor,
    this.titleSize,
    this.titleLetterSpacing = 0.03,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Padding(
      padding: EdgeInsets.only(
        top: marginTop ?? Tokens.secMarginTop,
        bottom: marginBottom ?? Tokens.secMarginBottom,
        left: 2,
        right: 2,
      ),
      child: Row(
        children: [
          // 原型 .sec h2 不参与压缩；可压缩的是中间横线 .line。
          // 之前 title 用 Flexible + ellipsis，ASR 型号更长时会把标题挤成「语音识别 ...」。
          Text(
            title,
            style: TextStyle(
              fontSize: titleSize ?? 13,
              fontWeight: FontWeight.w600,
              letterSpacing: titleLetterSpacing,
              color: titleColor ?? p.t2,
            ),
          ),
          if (fixedTag != null) ...[
            const SizedBox(width: 6),
            _DashedTag(text: fixedTag!, color: p.t3),
          ],
          if (chipTag != null) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(
                border: Border.all(color: p.accentLine),
                color: p.accentSoft,
                borderRadius: BorderRadius.circular(99),
              ),
              child: Text(chipTag!, style: TextStyle(fontSize: 10, color: p.accent)),
            ),
          ],
          if (showLine) ...[
            const SizedBox(width: 6),
            Expanded(child: Container(height: 1, color: p.line)),
          ],
          if (model != null) ...[
            const SizedBox(width: 6),
            // 360dp 真机上 Android 中文字体比浏览器宽，收紧间距 + 8.5px
            // 才能让「Qwen3-ASR 0.6B」整行显示，同时标题保持完整。
            //
            // 但型号也可能长到放不下（合包后是「Kokoro+Supertonic」）：给它
            // Flexible，空间不够时自己收窄并打省略号，而不是把整行撑破 ——
            // 标题和标签是不压缩的，横线已被 Expanded 压到 0 之后就只能靠这里。
            //
            // **外面必须再包一层右对齐**：Flexible 只负责「给多大空间」，而
            // Text 的尺寸仍等于文字宽度、被 Row 放在这段空间的起始位置。
            // 型号短的时候（「Qwen3-0.6B」比 ASR 那行短一截）右边就悬出半段
            // 空白，看着像在横线和行尾之间居中，而不是贴着行尾 —— 三张卡片
            // 因此左一条右一条，怎么摆都不齐。
            Flexible(
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Text(
                  model!,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 8.5, color: p.t3),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashedTag extends StatelessWidget {
  final String text;
  final Color color;
  const _DashedTag({required this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Stack(
      alignment: Alignment.center,
      children: [
        // 原型 L413：border:1px dashed var(--line-2)
        Positioned.fill(child: CustomPaint(painter: _DashedOutlinePainter(color: p.line2))),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          child: Text(text, style: TextStyle(fontSize: 10, color: color)),
        ),
      ],
    );
  }
}

/// 用 PathMetric 逐段截取，绘制 1px 虚线圆角边框（Flutter 无原生 dashed Border）。
class _DashedOutlinePainter extends CustomPainter {
  final Color color;
  const _DashedOutlinePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    const dash = 3.0;
    const gap = 3.0;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = color;
    final path = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(99)));
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = distance + dash;
        final end = next > metric.length ? metric.length : next;
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedOutlinePainter old) => old.color != color;
}

/// 原型 .lang-bar：源语种胶囊 + 单向/双向箭头 + 目标语种胶囊。
///
/// 箭头只管**形状**：`swappable` 为真用双向 ⇄（面对面是来回说的），
/// 否则单向 →（文字 / 拍照 / 听译都是定方向）。**两种形状都能点**，一下把
/// 源和目标对调 —— 用户反馈「单箭头点了没反应，应该也能切换」。
class LangBar extends StatelessWidget {
  /// 两个语种胶囊的**固定**宽度（px）。
  ///
  /// 以前胶囊宽度由文字撑开：「中文」的文字只有约 28px、「English」约 49px，
  /// 整行又是居中的 —— 换语种或点中间箭头对调时，两个胶囊会一起左右移动，
  /// 用户看到的就是「切换会闪」（用户反馈原话：源语言和目标语言切换会闪，要固定住）。
  ///
  /// 固定后整行总宽恒定，连外层 [FittedBox] 的缩放比例也恒定，位置彻底不动。
  /// 128 的取舍：文字区 = 128 − 18×2(左右 padding) − 8(间距) − 14(chevron) = 70px，
  /// 正好容下最长的常用名「Portuguese」和五个汉字；再长的（Haitian Creole /
  /// 海地克里奥尔语约 98px）在内部等比缩到约 10px，**不截断、不出省略号**。
  static const double pillWidth = 128;

  final String src;
  final String tgt;
  final bool swappable;
  final VoidCallback? onTapSrc;
  final VoidCallback? onTapTgt;
  final VoidCallback? onSwap;

  const LangBar({
    super.key,
    required this.src,
    required this.tgt,
    this.swappable = false,
    this.onTapSrc,
    this.onTapTgt,
    this.onSwap,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Padding(
      // 原型 L163：padding:14px 0 18px
      padding: const EdgeInsets.only(top: 14, bottom: 18),
      // 窄屏兜底：整行按内容排，放不下就整体等比缩小，绝不溢出、也不换行。
      //
      // 语言栏是全站共用的，两个胶囊的宽度由语种名长度决定。320 宽的老机型
      // （iPhone SE 一代 / 早年安卓）装「中文 → English」就已经顶到右边界，
      // 换成「Español → Bahasa Indonesia」这类长名字直接溢出被裁。
      // 放得下时 scaleDown 不缩放，视觉与原来 1:1 一致。
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _LangPill(label: src, color: p, onTap: onTapSrc),
            // 4 + 44 + 4 = 原来的 16 + 20 + 16：热区放大到 44 宽，视觉间距不变。
            const SizedBox(width: 4),
            _SwapArrow(
              icon: swappable ? 'swap' : 'arrowR',
              color: p.t2,
              onTap: onSwap,
            ),
            const SizedBox(width: 4),
            _LangPill(label: tgt, color: p, onTap: onTapTgt),
          ],
        ),
      ),
    );
  }
}

/// 语种栏中间那枚箭头：44×40 的可点热区，按下缩到 0.82 再回弹。
///
/// 图标只有 20px，直接拿它当热区基本点不中；按下反馈是必需的，否则用户不知道
/// 刚才那一下到底有没有生效（对调只换了两个字，很容易看漏）。
class _SwapArrow extends StatefulWidget {
  final String icon;
  final Color color;
  final VoidCallback? onTap;

  const _SwapArrow({required this.icon, required this.color, this.onTap});

  @override
  State<_SwapArrow> createState() => _SwapArrowState();
}

class _SwapArrowState extends State<_SwapArrow> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Semantics(
      button: enabled,
      label: '对调源语言和目标语言',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTapCancel: enabled ? () => setState(() => _down = false) : null,
        child: SizedBox(
          width: 44,
          height: 40,
          child: Center(
            child: AnimatedScale(
              scale: _down ? 0.82 : 1,
              duration: const Duration(milliseconds: 90),
              curve: Curves.easeOut,
              child: ProtoIconWidget(widget.icon, size: 20, color: widget.color),
            ),
          ),
        ),
      ),
    );
  }
}

class _LangPill extends StatelessWidget {
  final String label;
  final Palette color;
  final VoidCallback? onTap;
  const _LangPill({required this.label, required this.color, this.onTap});

  /// 胶囊左右内边距 / 文字与 chevron 的间距 / chevron 尺寸，见 [LangBar.pillWidth]。
  static const double _padH = 18;
  static const double _gap = 8;
  static const double _chev = 14;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      // 宽度写死：语种名长短不再影响胶囊尺寸（见 [LangBar.pillWidth]）。
      child: SizedBox(
        width: LangBar.pillWidth,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: _padH, vertical: 10),
          decoration: BoxDecoration(
            color: color.panel2,
            border: KunjingAiTheme.config.value.hairlineBorder
                ? Border.all(color: color.pillLine)
                : null,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Row(
            children: [
              // 文字区用 Expanded 吃掉剩余宽度，**不硬算像素** ——
              // 1px 边框会向内再挤 2px，算出来的定值会差 2px 造成 overflow。
              // 名字超出就等比缩小（scaleDown 只缩不放），保持居中；
              // 不用省略号 —— 「海地克里…」这种截断反而认不出是哪个语种。
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.center,
                  child: Text(label, maxLines: 1, style: TextStyle(fontSize: 14, color: color.t1)),
                ),
              ),
              const SizedBox(width: _gap),
              ProtoIconWidget('chev', size: _chev, color: color.t3),
            ],
          ),
        ),
      ),
    );
  }
}

/// 原型 .bubble：同传听译原文/译文气泡 + 喇叭。
///
/// 喇叭有两态：空闲是扬声器图标、可点；**播报中换成跳动波形且不可点**
/// （播放时再点等于重复播报，用户明确要求此时不响应）。
/// 状态直接读 [TtsService.speaking]，这样听译页、历史详情页的气泡行为一致。
class ChatBubble extends StatelessWidget {
  final String src;
  final String mt;
  final VoidCallback? onSpeak;

  /// 整块气泡都能点播报。
  ///
  /// 只给「记录详情」这种**回看**场景开：那里用户的目标明确就是听这句，
  /// 让他去瞄右侧那个 40 的小圆是没必要的折磨（用户反馈「不太容易点到」）。
  ///
  /// 听译页不要开 —— 录音时用户会频繁滚动列表，手指轻微抖动就触发播报，
  /// 会一直念，很吵。
  final bool tapAnywhere;

  /// 这条气泡的身份，播报状态按它匹配（不传则退回按译文文本匹配）。
  ///
  /// 同传里同一句连着出现两条是常态（用户真的把同一句话说了两遍），
  /// 按文本匹配会让两条同时变成波形、同时被禁点。听译页给每条气泡一个 id。
  final Object? speakTag;

  /// 这条译文的语种只出文字、不能播报：喇叭置灰（仍可点，点了给说明）。
  final bool textOnly;

  /// 占位态：这句还在识别，字还没出来。
  ///
  /// 听译页取到一段音频就先把流式气泡挂出来（`_partial = ''`），真正出字要
  /// 1~2 秒。不区分这个状态的话，屏幕上会是一张**什么都没有的空卡片**，右侧
  /// 还挂着一个点不动的喇叭 —— 用户的原话是「识别会有这样的空页面」。
  /// 置成 true 时原文用弱色、并且不画喇叭（没有可念的东西，摆个喇叭只会误导）。
  final bool muted;

  const ChatBubble({
    super.key,
    required this.src,
    required this.mt,
    this.onSpeak,
    this.tapAnywhere = false,
    this.speakTag,
    this.textOnly = false,
    this.muted = false,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge([TtsService.instance.speaking, TtsService.instance.preparing]),
      builder: (context, _) {
        final playing = TtsService.matches(
          TtsService.instance.speaking.value,
          text: mt,
          tag: speakTag,
        );
        final preparing = TtsService.matches(
          TtsService.instance.preparing.value,
          text: mt,
          tag: speakTag,
        );
        final canTap = !(playing || preparing) && onSpeak != null;
        final bubble = Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
          decoration: BoxDecoration(
            color: p.card,
            border: Border.all(color: p.line),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(src,
                        style: TextStyle(
                            fontSize: 14,
                            height: 1.5,
                            color: muted ? p.t3 : p.t1)),
                    // 译文为空时不画那一行：流式识别的临时气泡只有原文，
                    // 留一个 7px + 空 Text 会让卡片莫名比原文高出一截。
                    if (mt.isNotEmpty) ...[
                      const SizedBox(height: 7),
                      Text(mt, style: TextStyle(fontSize: 13, height: 1.5, color: p.t2)),
                    ],
                  ],
                ),
              ),
              // 占位态不画喇叭：这一句还没字，没有可播的东西。
              if (!muted) ...[
                const SizedBox(width: 14),
                SpeakCircle(
                  size: 40,
                  iconSize: 19,
                  playing: playing,
                  preparing: preparing,
                  // tapAnywhere 时手势提到外层，内部不能再挂一份，否则一次点击会
                  // 触发两遍（连续播报同一句）。
                  onTap: tapAnywhere ? null : (canTap ? onSpeak : null),
                  textOnly: textOnly,
                  p: p,
                ),
              ],
            ],
          ),
        );
        if (!tapAnywhere || !canTap) return bubble;
        return GestureDetector(
          onTap: onSpeak,
          behavior: HitTestBehavior.opaque,
          child: bubble,
        );
      },
    );
  }
}

/// 圆形播报按钮：空闲显示喇叭图标，[preparing] 时转小圈，[playing] 时换成跳动波形。
///
/// 三态是分开的：合成要 1~2s，这段时间只转圈不出声；出声了才换成波形。
/// 两态合成一个「忙」会让用户分不清「在准备」和「在念」。
class SpeakCircle extends StatelessWidget {
  final double size;
  final double iconSize;
  final bool playing;
  final bool preparing;
  final VoidCallback? onTap;
  final Palette p;

  /// 语种只出文字、没有合成引擎：喇叭置灰，but 仍可点（点了给「仅文字」文案）。
  /// 视觉上和亮色喇叭区分开，用户不必点一次才知道念不出来。
  final bool textOnly;

  /// 触摸热区的边长。
  ///
  /// 视觉是 [size]，热区固定 56：原来热区等于圆的 40，比 Material 建议的
  /// 48 下限还小一圈，拇指落在圆边缘就点不动。
  ///
  /// 48 也不够 —— 真机上「记录详情」里回看时更难命中（列表本身还能滚，
  /// 手指一歪就被判成拖动）。56 相当于圆外多出 8px 的透明缓冲，视觉完全不变。
  ///
  /// 单独暴露成静态函数是因为**布局要用它算宽度** —— 面对面那种
  /// `气泡(≤300) + 间距 + 圆点` 的行，按视觉尺寸 36 算会算少 20px，直接溢出。
  static double hitSizeOf(double size) => math.max(56.0, size + 16);

  const SpeakCircle({
    super.key,
    required this.size,
    required this.iconSize,
    required this.playing,
    required this.p,
    this.preparing = false,
    this.onTap,
    this.textOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    final busy = playing || preparing;
    final circle = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: textOnly ? p.panel2 : p.accentSoft,
        border: textOnly
            ? (KunjingAiTheme.config.value.hairlineBorder
                ? Border.all(color: p.line)
                : null)
            : Border.all(color: p.accentLine),
      ),
      child: playing
          ? Center(child: SpeakingWaves(color: p.accent, height: iconSize))
          : preparing
              // 合成中：转圈。直径跟着图标走，换态时视觉重量不变。
              ? Center(
                  child: SizedBox(
                    width: iconSize,
                    height: iconSize,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                    ),
                  ),
                )
              : ProtoIconWidget('speaker', size: iconSize, color: textOnly ? p.t3 : p.accent),
    );

    // 注意尺寸**必须与状态无关**：播放中若缩回 40，波形出现的一瞬间周围
    // 元素会跟着挪一下。
    final tapSize = hitSizeOf(size);
    final body = busy || onTap == null
        // 播放/合成中不给手势：点了也是重复播报，还会打断当前这句。
        ? Center(child: circle)
        : GestureDetector(
            onTap: onTap,
            behavior: HitTestBehavior.opaque,
            child: Center(child: circle),
          );
    return SizedBox(width: tapSize, height: tapSize, child: body);
  }
}

/// 「正在播放」的小动画：三根起伏的竖条。
///
/// 用一根 AnimationController 驱动三条不同相位的正弦，比三根各自 repeat 的
/// 轻，也不会因为相位漂移出现整排同起同落。
class SpeakingWaves extends StatefulWidget {
  final Color color;
  final double height;
  final int bars;
  const SpeakingWaves({
    super.key,
    required this.color,
    this.height = 18,
    this.bars = 3,
  });

  @override
  State<SpeakingWaves> createState() => _SpeakingWavesState();
}

class _SpeakingWavesState extends State<SpeakingWaves> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final barW = widget.height * 0.16;
    return SizedBox(
      height: widget.height,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (var i = 0; i < widget.bars; i++) ...[
                if (i > 0) SizedBox(width: barW * 0.8),
                _bar(i, barW),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _bar(int i, double barW) {
    final phase = _c.value + i * 0.28;
    // 0.35..1.0 之间起伏，最矮也看得见，不会像消失了
    final t = 0.35 + 0.65 * (0.5 + 0.5 * math.sin(2 * math.pi * phase));
    return Container(
      width: barW,
      height: widget.height * t,
      decoration: BoxDecoration(
        color: widget.color,
        borderRadius: BorderRadius.circular(barW),
      ),
    );
  }
}

/// 原型 .pkg-progress / .pkg-meta：资源包下载进度条。
///
/// L1922-1923 / L1974-1975：进度条下面是一行 `.pkg-meta`，
/// **左**边「已下载 / 总量」（10.5px / t3 色），**右**边百分比
/// （10.5px / t2 色，`margin-left:auto`）。旧实现只画了左侧一个百分比，
/// 少了体积信息、百分比也站错了边，按原型补回。
class PkgProgress extends StatelessWidget {
  final double progress; // 0..1
  final String pctText;
  /// 「264 MB / 512 MB」这类体积文案；由调用方按真实字节或原型桩值算好。
  final String sizeText;
  /// 下载中实时网速（如「1.2 MB/s」）；null 时不占位（暂停 / 校验 / 完成态）。
  final String? speedText;
  const PkgProgress({
    super.key,
    required this.progress,
    required this.pctText,
    required this.sizeText,
    this.speedText,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        Container(
          height: 6,
          decoration: BoxDecoration(
            color: p.t3.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(99),
          ),
          child: FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: progress.clamp(0.0, 1.0),
            child: Container(decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(99))),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Text(sizeText, style: TextStyle(fontSize: 10.5, color: p.t3)),
            if (speedText != null) ...[
              const SizedBox(width: 6),
              Text('· $speedText', style: TextStyle(fontSize: 10.5, color: p.t3)),
            ],
            const SizedBox(width: 10), // 原型 .pkg-meta gap:10px
            const Spacer(), // 原型 .pkg-pct margin-left:auto
            Text(pctText, style: TextStyle(fontSize: 10.5, color: p.t2)),
          ],
        ),
      ],
    );
  }
}

/// 原型 .toast：底部提示。
///
/// [bottom] 是距屏幕底部的距离。默认 110 适合底部没有控件遮挡的页面；
/// 自带底部操作条的页面（同传听译的录音条高 196）必须传更大的值，否则提示
/// 会正好压在用户正在按的按钮上。
void showProtoToast(BuildContext context, String message, {double bottom = 110}) {
  final overlay = Overlay.of(context);
  final p = Tokens.of(context);
  late OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => Positioned(
      left: 0,
      right: 0,
      bottom: bottom,
      child: Center(
        child: Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
            decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(99)),
            child: Text(message, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.onAccent)),
          ),
        ),
      ),
    ),
  );
  overlay.insert(entry);
  Future.delayed(const Duration(milliseconds: 1800), () => entry.remove());
}
