import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/l10n/app_strings.dart';

import '../../app/tokens.dart';
import 'noise_audio.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-noise：白噪音两列网格 + 定时关闭四档 + 播放状态栏，1:1 还原。
/// W12 接入真实出声（audioplayers / 本地合成）；此处先建 UI 与状态。
class NoisePage extends StatefulWidget {
  /// 测试可注入 RecordingNoiseAudio；真机默认走 audioplayers。
  final NoiseAudio? audio;

  const NoisePage({super.key, this.audio});

  @override
  State<NoisePage> createState() => _NoisePageState();
}

class _NoisePageState extends State<NoisePage> {
  late final NoiseAudio _audio;
  Timer? _countdownTimer;

  // 第三项 / label 存 i18n key，渲染时由 context.t() 取当前界面语言。
  static const scenes = [
    ('rain', 'rain', 'noise.rain'),
    ('wave', 'wave2', 'noise.wave'),
    ('fire', 'fire', 'noise.fire'),
    ('forest', 'tree', 'noise.forest'),
    ('cricket', 'bars', 'noise.cricket'),
    ('cafe', 'cup', 'noise.cafe'),
    ('wind', 'wind', 'noise.wind'),
    ('stream', 'wave', 'noise.stream'),
    ('thunder', 'bolt', 'noise.thunder'),
    ('night', 'moon', 'noise.night'),
  ];
  static const List<({String label, int minutes})> timers = [
    (label: 'noise.none', minutes: 0),
    (label: 'noise.min15', minutes: 15),
    (label: 'noise.min30', minutes: 30),
    (label: 'noise.min60', minutes: 60),
  ];

  String _scene = 'rain';
  int _timer = 15;
  bool _playing = false;
  int _remaining = 0; // 定时关闭剩余秒数

  String get _sceneName => scenes.firstWhere((s) => s.$1 == _scene).$3;

  @override
  void initState() {
    super.initState();
    _audio = widget.audio ?? AudioPlayersNoiseAudio();
    _remaining = _timer * 60;
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _audio.dispose();
    super.dispose();
  }

  void _startPlayback() {
    _audio.play(_scene);
    // 切换场景时 _playing 可能已为 true，仍需 rebuild 以刷新状态栏场景名。
    if (mounted) setState(() => _playing = true);
    _resetCountdown();
  }

  void _stopPlayback() {
    _countdownTimer?.cancel();
    _remaining = _timer * 60;
    _audio.stop();
    if (_playing) setState(() => _playing = false);
  }

  void _resetCountdown() {
    _countdownTimer?.cancel();
    if (_timer == 0) {
      _remaining = 0;
      return;
    }
    _remaining = _timer * 60;
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _remaining--);
      if (_remaining <= 0) _stopPlayback();
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      body: Stack(
        // 必须 expand：确保 Tab 栏贴屏幕底，而非随内容高度缩水。
        fit: StackFit.expand,
        children: [
          // 原型 .body.has-safe{padding-top:56px}：固定 56，与首页/我的保持一致
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(top: 56, bottom: 96),
              child: Column(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                      child: Column(
                        children: [
                          // 原型 L651：<div class="sec" style="margin-top:0">
                          SecHeader(title: context.t('noise.scene'), marginTop: 0),
                          // 原型 .noise-card：padding16*2 + 图标44 + gap11 + 文字 ≈ 107
                          GridView.builder(
                            shrinkWrap: true,
                            // 不显式给 padding 时，GridView 会当 primary scroll view
                            // 自动套 MediaQuery.padding，真机上等于在标题下多出一个状态栏高度。
                            padding: EdgeInsets.zero,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: scenes.length,
                            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              mainAxisSpacing: 12,
                              crossAxisSpacing: 12,
                              mainAxisExtent: 107,
                            ),
                            itemBuilder: (context, i) {
                              final s = scenes[i];
                              return _NoiseCard(
                                icon: s.$2,
                                label: context.t(s.$3),
                                selected: s.$1 == _scene,
                                playing: s.$1 == _scene && _playing,
                                p: p,
                                // TC-NZ-02：点卡片仅切选中态；已在播放时切歌，不默认开始播放。
                                onTap: () {
                                  final wasPlaying = _playing;
                                  setState(() => _scene = s.$1);
                                  if (wasPlaying) _audio.play(_scene);
                                },
                                // TC-NZ-03：圆形按钮切播放/暂停。
                                onPlayTap: () {
                                  if (_scene == s.$1) {
                                    _playing ? _stopPlayback() : _startPlayback();
                                  } else {
                                    _scene = s.$1;
                                    _startPlayback();
                                  }
                                },
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 原型 L462：.timer-panel{flex:none;margin-top:14px}
                  const SizedBox(height: 14),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                    child: _timerPanel(p: p),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(
                      left: Tokens.bodyPadH,
                      right: Tokens.bodyPadH,
                      top: 12,
                    ),
                    child: _sleepBar(p: p),
                  ),
                ],
              ),
            ),
          ),
          const ProtoTabBar(currentIndex: 1),
        ],
      ),
    );
  }

  Widget _timerPanel({required Palette p}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 原型 L656：.timer-panel .sec{margin:0 0 10px}
        SecHeader(title: context.t('noise.timer'), marginTop: 0, marginBottom: 10),
        Wrap(
          spacing: 8,
          children: [
            for (final t in timers)
              GestureDetector(
                onTap: () {
                  setState(() => _timer = t.minutes);
                  if (_playing) _resetCountdown();
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
                  decoration: BoxDecoration(
                    border: Border.all(color: _timer == t.minutes ? p.accentLine : p.line),
                    color: _timer == t.minutes ? p.accentSoft : p.t3.withValues(alpha: 0.03),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    context.t(t.label),
                    style: TextStyle(fontSize: 12, color: _timer == t.minutes ? p.accent : p.t2),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _sleepBar({required Palette p}) {
    final mm = (_remaining ~/ 60).toString().padLeft(2, '0');
    final ss = (_remaining % 60).toString().padLeft(2, '0');
    final timerText = !_playing
        ? context.t('noise.stoppedHint')
        : _timer == 0
            ? context.t('noise.noneCont')
            : context.t('noise.autoClose', {'t': '$mm:$ss'});
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(
        border: Border.all(color: _playing ? p.accentLine : p.line),
        color: _playing ? p.accentSoft : p.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          _Waveform(playing: _playing, p: p),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${context.t(_sceneName)} · ${_playing ? context.t('noise.playing') : context.t('noise.stopped')}',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.t1)),
                const SizedBox(height: 3),
                Text(timerText, style: TextStyle(fontSize: 10, color: p.t3)),
              ],
            ),
          ),
          GestureDetector(
            onTap: () => _playing ? _stopPlayback() : _startPlayback(),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                // 原型 .btn.ghost：background:rgba(255,255,255,.06) + border:1px var(--line-2)
                color: Tokens.white06,
                border: Border.all(color: p.line2),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(_playing ? context.t('noise.stop') : context.t('noise.play'), style: TextStyle(fontSize: 12, color: p.t1)),
            ),
          ),
        ],
      ),
    );
  }
}

/// 原型 L466-472：6 根 2px 竖条、gap 2px、6↔18px 交错动画；停止态固定 5px。
class _Waveform extends StatefulWidget {
  final bool playing;
  final Palette p;
  const _Waveform({required this.playing, required this.p});

  @override
  State<_Waveform> createState() => _WaveformState();
}

class _WaveformState extends State<_Waveform> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1000));
    if (widget.playing) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant _Waveform old) {
    super.didUpdateWidget(old);
    if (widget.playing && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.playing && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  // @keyframes wv：0%/100% -> 6px，50% -> 18px；每根错开相位形成交错。
  double _height(int i) {
    if (!widget.playing) return 5;
    final v = (_controller.value + i * 0.16) % 1.0;
    return 6 + 12 * (1 - (2 * v - 1).abs());
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.playing ? widget.p.accent : widget.p.t3.withValues(alpha: 0.6);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return SizedBox(
          height: 20,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (var i = 0; i < 6; i++) ...[
                if (i > 0) const SizedBox(width: 2),
                Container(
                  width: 2,
                  height: _height(i),
                  decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2)),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _NoiseCard extends StatelessWidget {
  final String icon, label;
  final bool selected, playing;
  final Palette p;
  final VoidCallback onTap;
  final VoidCallback onPlayTap;
  const _NoiseCard({
    required this.icon,
    required this.label,
    required this.selected,
    required this.playing,
    required this.p,
    required this.onTap,
    required this.onPlayTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          // 原型 .noise-card 默认背景 var(--card)，仅选中播放态才 accent-soft。
          color: playing ? p.accentSoft : p.card,
          border: Border.all(color: selected ? p.accentLine : p.line),
          borderRadius: BorderRadius.circular(Tokens.rNoise),
        ),
        child: Stack(
          // 原型 .np 定位 top:14/right:14（相对卡片边缘），此处叠在 16px 内边距上
          // 用 -2 还原；Stack 默认 Clip.hardEdge 会把超出内容区的左上圆弧裁掉，
          // 导致圆形按钮缺口 / 暂停圆被切平，必须关闭裁剪。
          clipBehavior: Clip.none,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: p.accentSoft,
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: ProtoIconWidget(icon, size: 22, color: p.accent),
                ),
                const SizedBox(height: 11),
                // 原型 L454：.noise-card .nt b{font-size:13.5px}，<b> 默认 700
                // 英文场景名更长，锁单行避免卡片内 Column 溢出（中文界面外观不变）。
                Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                    // height 1.15：中文字体行高比浏览器大，不压低会在卡片里溢出
                    style: TextStyle(fontSize: 13.5, height: 1.15, fontWeight: FontWeight.w700, color: p.t1)),
              ],
            ),
            Positioned(
              top: -2,
              right: -2,
              child: GestureDetector(
                onTap: onPlayTap,
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    // 原型 .np：未播放 rgba(255,255,255,.06) + 1px --line-2；
                    // 播放态 .noise-card.on .np：background --accent + border-color:transparent（保留 1px）
                    color: playing ? p.accent : Tokens.white06,
                    border: Border.all(color: playing ? Colors.transparent : p.line2),
                  ),
                  // 原型 play 为 fill-only 实心三角：path M7 4l12 8-12 8z 在 24×24 viewBox
                  // 内仅占 12×16，CSS svg 宽高 15px → 三角约 7.5×10px（圆圈 34px 的小三角）。
                  // 用 CustomPainter 按 viewBox 比例绘制，避免 flutter_svg 描边放大；
                  // 外层 Center 保证 SizedBox 15×15 不被 Container 拉伸到 32×32。
                  // pause 仍是原型 stroke 图标，保留 ProtoIconWidget。
                  // 原型 .np 内 svg 固定 15×15（34px 圆内居中）；Container 的固定宽高
                  // 会给子节点紧约束，必须用 Center + SizedBox 锁死 15px，否则图标
                  // 被拉到 34px、暂停条过粗且贴边。
                  child: playing
                      ? Center(
                          child: SizedBox(
                            width: 15,
                            height: 15,
                            child: ProtoIconWidget('pause', size: 15, color: Colors.white),
                          ),
                        )
                      : Center(
                          child: SizedBox(
                            width: 15,
                            height: 15,
                            child: CustomPaint(painter: _PlayTrianglePainter(p.t1)),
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

/// 原型 ICONS.play 的实心三角（path "M7 4l12 8-12 8z"，viewBox 0 0 24 24）。
/// 用 CustomPainter 直接按 viewBox 比例绘制，避免 flutter_svg 给带 fill 的 path
/// 额外描边导致三角形放大、溢出圆形按钮。
class _PlayTrianglePainter extends CustomPainter {
  final Color color;
  const _PlayTrianglePainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 24;
    final sy = size.height / 24;
    final path = Path()
      ..moveTo(7 * sx, 4 * sy)
      ..lineTo(19 * sx, 12 * sy)
      ..lineTo(7 * sx, 20 * sy)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _PlayTrianglePainter old) => old.color != color;
}
