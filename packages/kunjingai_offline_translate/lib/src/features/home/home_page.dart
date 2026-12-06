import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-home：设备 Hero 卡 + 六宫格，1:1 还原。
class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      body: Stack(
        // 必须 expand：否则 Stack 会缩到 SingleChildScrollView 内容高度，
        // Positioned(bottom:0) 的 Tab 栏会悬在内容底部而非屏幕底部。
        fit: StackFit.expand,
        children: [
          // 原型 .body.has-safe{padding-top:56} 的 56 已含状态栏区域，
          // 不能再叠 SafeArea 的 top inset，否则真机顶部会多出一个状态栏高度。
          SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 56, bottom: 96),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _HeroCard(p: p),
                    const SizedBox(height: 22),
                    _Dock(p: p),
                  ],
                ),
              ),
            ),
          ),
          const ProtoTabBar(currentIndex: 0),
        ],
      ),
    );
  }
}

class _HeroCard extends StatelessWidget {
  final Palette p;
  const _HeroCard({required this.p});

  @override
  Widget build(BuildContext context) {
    final st = AppScope.of(context);
    // 原型 #heroOff：未连接（首次安装默认态）与已连接是两套卡片
    if (!st.deviceConnected) return _buildUnconnected(context);
    // W10：名字 / MAC / 电量全部来自系统蓝牙。电量读不到就是 -1（耳机固件不报），
    // 这时整条隐藏但保留高度 —— 宁可少一行，也不显示一个假的百分比。
    final name = st.deviceName ?? '—';
    final mac = st.deviceMac;
    final battery = st.deviceBattery;
    return GestureDetector(
      onTap: () => st.openBluetoothSettings(),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 124),
        child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [p.card2, p.card]),
          border: Border.all(color: p.line),
          borderRadius: BorderRadius.circular(Tokens.rHero),
        ),
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
              child: Row(
                children: [
                Container(
                  width: 88,
                  height: 88,
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: _HeroArt(color: p.accent),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(name, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: p.t1)),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, color: Tokens.ok)),
                          const SizedBox(width: 6),
                          Text(context.t('home.online'), style: TextStyle(fontSize: 12, color: p.t2)),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (battery >= 0)
                        Row(
                          children: [
                            Container(
                              width: 28,
                              height: 14,
                              decoration: BoxDecoration(border: Border.all(color: p.t2), borderRadius: BorderRadius.circular(4)),
                              child: Padding(
                                padding: const EdgeInsets.all(1.5),
                                // 内条按真实百分比缩，不再固定 21px（那等于写死 85%）。
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: FractionallySizedBox(
                                    widthFactor: (battery / 100).clamp(0.08, 1.0),
                                    child: Container(height: 8, decoration: BoxDecoration(color: Tokens.battery, borderRadius: BorderRadius.circular(2))),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text('$battery%', style: TextStyle(fontSize: 13, color: p.t1)),
                          ],
                        )
                      else
                        // 读不到电量：占住这一行的高度，避免卡片高度跳动。
                        const SizedBox(height: 20),
                      const SizedBox(height: 6),
                      Text(mac == null ? '' : 'MAC $mac', style: TextStyle(fontSize: 11, color: p.t3)),
                    ],
                  ),
                ),
                ],
              ),
            ),
            Positioned(
              top: 16,
              right: 16,
              child: Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  border: Border.all(color: p.line),
                  color: p.accent.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: ProtoIconWidget('chev', size: 18, color: p.t2),
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
  /// 原型 #heroOff：88px 蓝牙底板 + 「添加设备」小按钮，右侧无箭头。
  Widget _buildUnconnected(BuildContext context) {
    return GestureDetector(
      onTap: () => AppScope.of(context).openBluetoothSettings(),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 124),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [p.card2, p.card]),
            border: Border.all(color: p.line),
            borderRadius: BorderRadius.circular(Tokens.rHero),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
            child: Row(
              children: [
                Container(
                  width: 88,
                  height: 88,
                  decoration: BoxDecoration(
                    // 原型 .hero-art.off{background:rgba(62,211,176,.07);color:var(--t3)}
                    color: p.accent.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: Center(child: ProtoIconWidget('bluetooth', size: 40, color: p.t3)),
                ),
                const SizedBox(width: 16),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: p.accent,
                    borderRadius: BorderRadius.circular(10),
                    // 原型 .btn.primary 的投影
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x591F9D82),
                        blurRadius: 24,
                        offset: Offset(0, 10),
                        spreadRadius: -12,
                      ),
                    ],
                  ),
                  child: Text(
                    context.t('home.addDevice'),
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.24,
                      color: Colors.white,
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

class _HeroArt extends StatelessWidget {
  final Color color;
  const _HeroArt({required this.color});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SizedBox(width: 70, height: 70, child: CustomPaint(painter: _HeroArtPainter(color))),
    );
  }
}

class _HeroArtPainter extends CustomPainter {
  final Color color;
  _HeroArtPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 72;
    canvas.save();
    canvas.scale(scale);

    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7; // 虚线用 butt 端帽，保证 dash 长度与 SVG 一致
    // 原型 L600：外环 stroke-dasharray="3 4" / opacity .15
    _drawDashedCircle(canvas, const Offset(36, 36), 18, 3, 4, ring..color = color.withValues(alpha: 0.15));
    canvas.drawCircle(const Offset(36, 36), 14, ring..color = color.withValues(alpha: 0.25));

    final fill = Paint()..color = color;
    canvas.drawCircle(const Offset(36, 36), 10, fill);
    final white = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final path = Path()
      ..moveTo(33.2, 30.8)
      ..lineTo(39, 36.6)
      ..lineTo(34.7, 40)
      ..lineTo(34.7, 28)
      ..lineTo(39, 31.4)
      ..lineTo(33.2, 37.2);
    canvas.drawPath(path, white);
    canvas.drawCircle(const Offset(24, 36), 1.6, fill);
    canvas.drawCircle(const Offset(48, 36), 1.6, fill);

    // 原型 L606-614：左侧耳机装饰组（opacity .85）
    final deco = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color.withValues(alpha: 0.85);
    final decoFill = Paint()..color = color.withValues(alpha: 0.85);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(8, 33, 14, 9), const Radius.circular(3.5)),
      deco,
    );
    canvas.drawLine(const Offset(8, 36), const Offset(22, 36), deco);
    canvas.drawCircle(const Offset(15, 38.6), 0.7, decoFill);
    canvas.drawOval(Rect.fromCenter(center: const Offset(12, 32.6), width: 3.2, height: 4), deco);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(11.4, 33.9, 1.2, 2), const Radius.circular(0.6)),
      deco,
    );
    canvas.drawOval(Rect.fromCenter(center: const Offset(18, 32.6), width: 3.2, height: 4), deco);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(17.4, 33.9, 1.2, 2), const Radius.circular(0.6)),
      deco,
    );

    // 原型 L615-619：右侧双设备装饰组（opacity .85）
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(46, 33, 8, 6), const Radius.circular(2)),
      deco,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(57, 33, 8, 6), const Radius.circular(2)),
      deco,
    );
    canvas.drawLine(const Offset(54, 35), const Offset(57, 35), deco);
    canvas.drawLine(const Offset(46, 34), const Offset(43, 33), deco);
    canvas.drawLine(const Offset(65, 34), const Offset(68, 33), deco);

    canvas.restore();
  }

  /// SVG stroke-dasharray="dash gap"：沿圆周逐段绘制实线。
  void _drawDashedCircle(
    Canvas canvas,
    Offset center,
    double radius,
    double dash,
    double gap,
    Paint paint,
  ) {
    final period = dash + gap;
    final count = 2 * math.pi * radius / period;
    for (var i = 0; i < count; i++) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        i * period / radius,
        dash / radius,
        false,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HeroArtPainter old) => old.color != color;
}

class _Dock extends StatelessWidget {
  final Palette p;
  const _Dock({required this.p});

  // 第二项存 i18n key，渲染时由 context.t() 取当前界面语言。
  static const items = [
    ('interpret', 'dock.listen', AppRoutes.listen),
    ('chat', 'dock.face', AppRoutes.face),
    ('keyboard', 'dock.text', AppRoutes.text),
    ('camera', 'dock.camera', AppRoutes.camera),
    ('folder', 'dock.resources', AppRoutes.resources),
    ('clock', 'dock.history', AppRoutes.history),
  ];

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      shrinkWrap: true,
      // 显式锁死，避免部分机型上 GridView 被当 primary scroll view 自动套状态栏 inset。
      padding: EdgeInsets.zero,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: items.length,
      // 原型 .dock{grid;gap:14} + .dock-cell 实测高 99.5（390 宽下）
      //   22 上内边距 + 26 图标 + 12 间距 + 13px 文字 + 20 下内边距
      // 用 mainAxisExtent 锁死高度；childAspectRatio 会随卡宽换算，三行累计漂移 31px。
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 14,
        crossAxisSpacing: 14,
        mainAxisExtent: 99.5,
      ),
      itemBuilder: (context, i) {
        final item = items[i];
        return GestureDetector(
          onTap: () => AppNav.go(context, item.$3),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 22, 10, 20),
            decoration: BoxDecoration(
              color: p.card,
              border: Border.all(color: p.line),
              borderRadius: BorderRadius.circular(Tokens.rDock),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.start,
              children: [
                ProtoIconWidget(item.$1, size: 26, color: p.t1),
                const SizedBox(height: 12),
                // 行高锁 17px（≈原型浏览器 13px 字实际行盒）；Flutter 默认约 19 会把 99.5 的卡撑溢 1.5px。
                Text(
                  context.t(item.$2),
                  style: TextStyle(fontSize: 13, height: 17 / 13, color: p.t2),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
