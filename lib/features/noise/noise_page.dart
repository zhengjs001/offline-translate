import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';
import '../shell/app_tab_bar.dart';

import 'noise_audio.dart';
import 'noise_controller.dart';

/// 高保真原型 s-noise（12-25 改版）：白噪音两列网格 + 定时关闭四档 + 播放状态栏。
///
/// 播放状态提升到 App 级 [NoiseController]：切 Tab 不中断；进翻译页 / TTS 播报
/// 自动暂停、返回恢复。测试直接 pump 本页（无 [NoiseScope]）时退化为页面内
/// 自建 controller，仍可用 [audio] 注入静默实现。
class NoisePage extends StatefulWidget {
  /// 测试可注入 RecordingNoiseAudio；真机默认走 audioplayers。
  final NoiseAudio? audio;

  const NoisePage({super.key, this.audio});

  @override
  State<NoisePage> createState() => _NoisePageState();
}

class _NoisePageState extends State<NoisePage> {
  static const double _padH = 22;

  NoiseController? _owned;
  NoiseController? _controller;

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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scoped = NoiseScope.maybeOf(context);
    if (scoped != null) {
      _owned?.dispose();
      _owned = null;
      _controller = scoped;
    } else if (_controller == null) {
      _owned = NoiseController(audio: widget.audio);
      _controller = _owned;
    }
  }

  @override
  void dispose() {
    _owned?.dispose();
    super.dispose();
  }

  String _sceneName(NoiseController c) =>
      scenes.firstWhere((s) => s.$1 == c.scene).$3;

  @override
  Widget build(BuildContext context) {
    final c = _controller!;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final p = Tokens.of(context);
        return Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              // 原型 .body.has-safe{padding-top:56}：固定 56，与首页/我的保持一致
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.only(top: 56, bottom: 96),
                  child: Column(
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(horizontal: _padH),
                          child: Column(
                            children: [
                              // 原型 21 节：#s-noise 首个 .sec margin:0 2px 12px
                              SecHeader(
                                title: context.t('noise.scene'),
                                marginTop: 0,
                                marginBottom: 12,
                              ),
                              GridView.builder(
                                shrinkWrap: true,
                                padding: EdgeInsets.zero,
                                physics: const NeverScrollableScrollPhysics(),
                                itemCount: scenes.length,
                                gridDelegate:
                                    const SliverGridDelegateWithFixedCrossAxisCount(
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
                                    selected: s.$1 == c.scene,
                                    playing: s.$1 == c.scene && c.playing,
                                    p: p,
                                    // TC-NZ-02：点卡片仅切选中态；已在播放时切歌，不默认开始播放。
                                    onTap: () => c.selectScene(s.$1),
                                    // TC-NZ-03：圆形按钮切播放/暂停。
                                    onPlayTap: () => c.tapPlayButton(s.$1),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: _padH),
                        child: _timerPanel(context, p, c),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(left: _padH, right: _padH, top: 12),
                        child: _sleepBar(context, p, c),
                      ),
                    ],
                  ),
                ),
              ),
              const AppTabBar(currentIndex: 1),
            ],
          ),
        );
      },
    );
  }

  Widget _timerPanel(BuildContext context, Palette p, NoiseController c) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 原型 .phone #s-noise .timer-panel .sec h2：14/w600/t1/0
        SecHeader(
          title: context.t('noise.timer'),
          marginTop: 0,
          marginBottom: 10,
          titleColor: p.t1,
          titleSize: 14,
          titleLetterSpacing: 0,
        ),
        Wrap(
          spacing: 8,
          children: [
            for (final t in timers)
              GestureDetector(
                onTap: () => c.setTimer(t.minutes),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
                  decoration: BoxDecoration(
                    color: c.timerMinutes == t.minutes ? p.accent : p.panel2,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    context.t(t.label),
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      fontWeight: c.timerMinutes == t.minutes ? FontWeight.w600 : FontWeight.w500,
                      color: c.timerMinutes == t.minutes ? p.onAccent : p.t2,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  String _timerText(BuildContext context, NoiseController c) {
    if (!c.playing) return context.t('noise.stoppedHint');
    if (c.timerMinutes == 0) return context.t('noise.noneCont');
    final at = c.autoCloseAt;
    final hhmm = at == null
        ? ''
        : '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    return context.t('noise.autoClose', {'t': hhmm});
  }

  Widget _sleepBar(BuildContext context, Palette p, NoiseController c) {
    final playing = c.playing;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tile = dark ? p.accentSoft : p.panel;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(
        border: Border.all(color: playing ? p.accentLine : p.line),
        color: playing ? p.accentSoft : p.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          _Waveform(playing: playing, p: p),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${context.t(_sceneName(c))} · ${playing ? context.t('noise.playing') : context.t('noise.stopped')}',
                  style: TextStyle(fontSize: 12.5, height: 1.4, fontWeight: FontWeight.w600, color: p.t1),
                ),
                const SizedBox(height: 3),
                Text(
                  _timerText(context, c),
                  style: TextStyle(fontSize: 10, height: 1.4, color: p.t2),
                ),
              ],
            ),
          ),
          GestureDetector(
            onTap: c.toggle,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                color: tile,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                playing ? context.t('noise.stop') : context.t('noise.play'),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: p.t1),
              ),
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 原型 --tile：浅色纯白、深色 rgba(255,255,255,.07)（近似 accentSoft）
    final tile = dark ? p.accentSoft : p.panel;
    final active = playing;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          // 原型 21 节：默认 panel-2；仅选中描边 accent；播放中 panel 底 + accent 描边
          color: active ? p.panel : p.panel2,
          border: Border.all(color: selected ? p.accent : Colors.transparent),
          borderRadius: BorderRadius.circular(Tokens.rNoise),
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: active ? p.accent : tile,
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: ProtoIconWidget(icon, size: 22, color: active ? p.onAccent : p.t1),
                ),
                const SizedBox(height: 11),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.15,
                    fontWeight: FontWeight.w600,
                    color: p.t1,
                  ),
                ),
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
                    color: active ? p.accent : tile,
                  ),
                  child: active
                      ? Center(
                          child: SizedBox(
                            width: 15,
                            height: 15,
                            child: ProtoIconWidget('pause', size: 15, color: p.onAccent),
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
