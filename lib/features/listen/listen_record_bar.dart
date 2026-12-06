import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import 'listen_controls.dart';

/// 同声听译底部的控制条：计时行 + 大圆按钮 + 主文案 + 辅助提示。
///
/// 拆成独立 widget（而不是 State 里的一个方法）是为了能单测「按钮位置」：
/// 三个状态下按钮必须钉在同一个坐标。之前的写法是「有内容才渲染」——
/// 待机时没有计时行，录音中凭空多出 22+14px，整个 Column 长高、按钮被顶上去，
/// 用户刚按过的按钮跑了位，下一次就可能点空。
///
/// 现在四个槽位高度全部写死，空内容也占位，总高恒为 [totalHeight]。
class ListenRecordBar extends StatefulWidget {
  /// idle / recording / paused
  final String state;

  /// 本次收音时长（秒）。暂停后不再增长。
  final int seconds;

  /// 还在排队识别的句数。
  final int queued;

  /// 待机时按钮下方的文案键 —— ASR 可用性判断由调用方给，
  /// 不属于按钮状态机本身。
  final String idleLabelKey;

  /// 正在等识别队列排空：按钮置灰且不可点。
  final bool saving;

  /// 语音模型还在加载：按钮外面套一圈转动的扫描环。
  ///
  /// 和 [saving] 是两个意思，别混：加载中按钮仍是绿的（马上就能用），
  /// 只是先别点；saving 是灰的（请等我把话识别完）。
  final bool loading;

  final VoidCallback onTap;

  const ListenRecordBar({
    super.key,
    required this.state,
    required this.seconds,
    required this.idleLabelKey,
    required this.onTap,
    this.queued = 0,
    this.saving = false,
    this.loading = false,
  });

  /// 按钮尺寸与槽位高度。
  ///
  /// 这几个数字就是「按钮不跑位」的全部依据：任何一个跟着状态变，按钮就会
  /// 上下跳。改样式时只改这里，[totalHeight] 会自动跟着变。
  static const double buttonSize = 64;
  static const double timerSlot = 22;
  static const double timerGap = 14;
  static const double labelGap = 10;
  static const double labelSlot = 18;
  static const double hintGap = 5;
  static const double hintSlot = 15;
  static const double padTop = 20;
  static const double padBottom = 28;

  static const double totalHeight = padTop +
      timerSlot +
      timerGap +
      buttonSize +
      labelGap +
      labelSlot +
      hintGap +
      hintSlot +
      padBottom;

  /// 按钮的 key：单测靠它取矩形，比较三个状态下是否重合。
  static const micKey = ValueKey('listen-mic');

  /// 加载环的 key：单测据此确认「只有加载态才画环」。
  static const ringKey = ValueKey('listen-mic-ring');

  @override
  State<ListenRecordBar> createState() => _ListenRecordBarState();
}

class _ListenRecordBarState extends State<ListenRecordBar>
    with SingleTickerProviderStateMixin {
  /// 驱动扫描环旋转 + 话筒呼吸的唯一源。
  ///
  /// **只在加载期间 repeat**：常驻空转既耗电，也会让 widget 测试的
  /// `pumpAndSettle` 永远等不到停（面对面页的波形动画踩过同一个坑）。
  late final AnimationController _ring = AnimationController(
    vsync: this,
    duration: ListenControl.ringPeriod,
  );

  /// 系统开了「减少动画」时只画静态环，不转也不呼吸。
  bool _reduceMotion = false;

  bool get _showRing => widget.loading && !widget.saving;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant ListenRecordBar old) {
    super.didUpdateWidget(old);
    _syncTicker();
  }

  void _syncTicker() {
    if (_showRing && !_reduceMotion) {
      if (!_ring.isAnimating) _ring.repeat();
      return;
    }
    if (_ring.isAnimating) _ring.stop();
    // 归零而不是停在当前角度：下次进加载态从头转，不会从某处跳出来。
    if (_ring.value != 0) _ring.value = 0;
  }

  @override
  void dispose() {
    _ring.dispose();
    super.dispose();
  }

  String _fmt(int s) {
    final m = (s ~/ 60).toString().padLeft(2, '0');
    final sec = (s % 60).toString().padLeft(2, '0');
    return '$m:$sec';
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final recording = widget.state == 'recording';
    final ctl = listenControl(widget.state, idleLabelKey: widget.idleLabelKey);
    // 待机时的文案是 ASR 可用性提示，按原型的 11px 小字走；
    // 录音中/暂停时它就是按钮语义本身，要能一眼读到。
    final labelSize = ctl.showTimer ? 13.0 : 11.0;
    final labelColor = ctl.showTimer ? p.t1 : p.t3;
    final iconSize = ctl.icon == 'play' ? 30.0 : 26.0;

    // 辅助提示：队列里还有句子在识别时优先报进度，否则录音中提示「停顿即出字」。
    final hint = widget.queued > 0
        ? context.t('listen.recognizingN', {'n': '${widget.queued}'})
        : (recording ? context.t('listen.liveHint') : '');

    final icon = ProtoIconWidget(ctl.icon, size: iconSize, color: Colors.white);

    return Padding(
      padding: const EdgeInsets.only(
        top: ListenRecordBar.padTop,
        bottom: ListenRecordBar.padBottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 槽位 1：计时。待机时留空，但高度照占。
          SizedBox(
            height: ListenRecordBar.timerSlot,
            child: !ctl.showTimer
                ? null
                : Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // 录音中红点，暂停时换灰点 —— 计时停着，一眼看出停了。
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: recording ? Tokens.danger : p.t3,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        _fmt(widget.seconds),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
          ),
          const SizedBox(height: ListenRecordBar.timerGap),
          // 槽位 2：大圆按钮。三个录音状态都在同一个位置，只换图标。
          GestureDetector(
            key: ListenRecordBar.micKey,
            onTap: widget.saving ? null : widget.onTap,
            // SizedBox 卡死 64：加载环比按钮大 12px，画在它**外面**。
            // 这里只要被撑大一点，整个槽位就长高、按钮上移，前功尽弃。
            child: SizedBox(
              width: ListenRecordBar.buttonSize,
              height: ListenRecordBar.buttonSize,
              child: Stack(
                alignment: Alignment.center,
                // 允许画到边界外（环外径 76 > 64）。
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: ListenRecordBar.buttonSize,
                    height: ListenRecordBar.buttonSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: widget.saving ? p.t3 : p.accent,
                      boxShadow: [
                        BoxShadow(
                          // 加载期间换成**居中**的柔光：常态那层 blur 18 + 下移 8
                          // 会伸到按钮外 26px，把 6px 的环间隙从下面填满，实测截图上
                          // 上半圈间隙清晰、下半圈糊在一起（亮弧像从按钮里长出来的
                          // 尾巴）。居中 + 收小后上下对称，环四周的缝一样宽。
                          color: p.accent.withValues(alpha: _showRing ? 0.26 : 0.5),
                          blurRadius: _showRing ? 14 : 18,
                          offset: Offset(0, _showRing ? 0 : 8),
                        ),
                      ],
                    ),
                    // 三角比话筒视觉上小一圈，单独放大到 30 才和另外两个图标等重。
                    child: Center(
                      child: _showRing && !_reduceMotion
                          // 只让图标跟着呼吸；按钮本体不重建。
                          ? AnimatedBuilder(
                              animation: _ring,
                              builder: (_, child) => Opacity(
                                opacity: ListenControl.pulseOpacity(_ring.value),
                                child: child,
                              ),
                              child: icon,
                            )
                          : icon,
                    ),
                  ),
                  // 环必须排在按钮**之后**。按钮的柔光 blurRadius 18 远超 6px 的
                  // 环间隙，画在环上面会把轨道和亮弧糊成一片（实测截图里整个环
                  // 都发白）。环只有半径 36.75~38 这几像素宽，压在按钮外面，
                  // 不会盖住按钮本身。
                  if (_showRing)
                    Positioned(
                      child: _LoadingRing(
                        key: ListenRecordBar.ringKey,
                        color: p.accent,
                        progress: _ring,
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: ListenRecordBar.labelGap),
          // 槽位 3：按钮语义。单行截断 —— ASR 不可用那类提示最长 26 字，
          // 在 13px 下也放得下一行，不会真的被省略。
          SizedBox(
            height: ListenRecordBar.labelSlot,
            child: Center(
              child: Text(
                context.t(ctl.labelKey),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: labelSize,
                  color: widget.saving ? p.t3 : labelColor,
                ),
              ),
            ),
          ),
          const SizedBox(height: ListenRecordBar.hintGap),
          // 槽位 4：辅助提示。空字符串也占位。
          SizedBox(
            height: ListenRecordBar.hintSlot,
            child: Center(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: p.t3),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 按钮外圈的加载环：一圈淡轨道 + 一段转动的亮弧。
///
/// 用 [CustomPaint] 而不是「两个 Container 套 Border」：只有一段弧要转，
/// 后者得把整圈一起转。这里把 `progress` 交给 painter 的 `repaint`，
/// 重绘范围就只有这 76×76，不牵动整页。
class _LoadingRing extends StatelessWidget {
  final Color color;
  final Animation<double> progress;

  const _LoadingRing({super.key, required this.color, required this.progress});

  @override
  Widget build(BuildContext context) {
    // 轨道透明度分档：深色主题的 accent 本身更暗（#1F9D82），14% 铺在近黑
    // 背景上等于没画（实测截图里只剩一段孤零零的弧），所以深色抬到 26%。
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      width: ListenControl.ringDiameter,
      height: ListenControl.ringDiameter,
      child: CustomPaint(
        painter: _RingPainter(
          color: color,
          trackAlpha: isDark ? 0.26 : 0.14,
          progress: progress,
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final Color color;
  final double trackAlpha;
  final Animation<double> progress;

  _RingPainter({
    required this.color,
    required this.trackAlpha,
    required this.progress,
  }) : super(repaint: progress);

  static const double _tau = 6.283185307179586;
  static const double _top = -1.5707963267948966;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    // 轨道：整圈。没有它，弧转到浅色背景上会像凭空出现。
    canvas.drawCircle(
      center,
      ListenControl.ringRadius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ListenControl.ringStroke
        ..color = color.withValues(alpha: trackAlpha),
    );
    // 亮弧：从 12 点起，按 progress 顺时针转。
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: ListenControl.ringRadius),
      _top + ListenControl.ringAngle(progress.value),
      ListenControl.ringArcFraction * _tau,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = ListenControl.ringStroke
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) =>
      old.color != color || old.trackAlpha != trackAlpha;
}
