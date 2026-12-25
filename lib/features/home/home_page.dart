import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

/// 「译了么」宿主首页（12-25 改版，对齐原型 s-home 01 / 03）。
///
/// 与 SDK 的 `HomePage` 的区别：设备区不再是渐变卡片，而是「居中标题 设备 +
/// 设备信息 / 产品组合图 + MAC」的极简布局；未连接态展示产品组合图与深色胶囊
/// 「添加设备」；六宫格入口与 SDK 共用同一份 [KunjingAiEntryGrid.items]。
///
/// 首页不再自带底栏，底栏由 [AppRouter.homePage] 用 `withAppTabBar` 叠上去。
class HostHomePage extends StatelessWidget {
  const HostHomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final st = AppScope.of(context);
    return AnimatedBuilder(
      animation: st,
      builder: (context, _) {
        return Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              // 原型 .body.has-safe{padding-top:56} 已含状态栏区域，不再叠 SafeArea.top
              SafeArea(
                top: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(top: 56, bottom: 96),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        st.deviceConnected
                            ? _ConnectedHero(p: p, st: st)
                            : _UnconnectedHero(p: p, st: st),
                        // 原型 .hero + .dock：已连接 margin-top 44；未连接 .is-off + .dock 22
                        SizedBox(height: st.deviceConnected ? 44 : 22),
                        _Dock(p: p),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 连接状态蓝（原型语义色：浅色 #3B82F6 / 深色 #6EA8FF，不随主色变化）。
Color _connectedBlue(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF6EA8FF)
        : const Color(0xFF3B82F6);

String _deviceImage({required bool connected, required bool dark}) {
  final state = connected ? 'on' : 'off';
  final theme = dark ? 'dark' : 'light';
  return 'assets/images/home_devices_${state}_$theme.jpg';
}

/// 已连接：标题「设备」→ 左对齐设备名 / 状态行（已连接 + 电量）→ 产品图 → MAC。
class _ConnectedHero extends StatelessWidget {
  final Palette p;
  final AppState st;
  const _ConnectedHero({required this.p, required this.st});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final blue = _connectedBlue(context);
    final name = st.deviceName ?? context.t('dev.name');
    final mac = st.deviceMac;
    final battery = st.deviceBattery;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => st.openBluetoothSettings(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text(
              context.t('home.offTitle'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 18,
                height: 25 / 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.18,
                color: p.t1,
              ),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            name,
            style: TextStyle(
              fontSize: 22,
              height: 28 / 22,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.22,
              color: p.t1,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 20,
            child: Row(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: blue),
                ),
                const SizedBox(width: 7),
                Text(
                  context.t('conn.on'),
                  style: TextStyle(
                    fontSize: 14,
                    height: 20 / 14,
                    fontWeight: FontWeight.w700,
                    color: blue,
                  ),
                ),
                if (battery >= 0) ...[
                  const SizedBox(width: 16),
                  CustomPaint(
                    size: const Size(26, 13),
                    painter: _BatteryPainter(color: blue, percent: battery),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '$battery%',
                    style: TextStyle(
                      fontSize: 15,
                      height: 20 / 15,
                      fontWeight: FontWeight.w700,
                      color: p.t1,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Image.asset(
              _deviceImage(connected: true, dark: dark),
              width: 230,
              height: 130,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
            ),
          ),
          if (mac != null && mac.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              'MAC $mac',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 18 / 13,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.26,
                color: p.t2,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 未连接：标题「设备」+ 产品组合图（margin-top 82）+ 胶囊「添加设备」。
class _UnconnectedHero extends StatelessWidget {
  final Palette p;
  final AppState st;
  const _UnconnectedHero({required this.p, required this.st});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => st.openBluetoothSettings(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text(
              context.t('home.offTitle'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 18,
                height: 25 / 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.18,
                color: p.t1,
              ),
            ),
          ),
          const SizedBox(height: 82),
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(dark ? 24 : 22),
              child: Image.asset(
                _deviceImage(connected: false, dark: dark),
                width: 230,
                height: 130,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ),
          const SizedBox(height: 22),
          Center(
            // UnconstrainedBox 让内层 Container 拿到无上界宽度，从而保持
            // max(112, 文字宽 + 48) 的 shrink-wrap 宽度；否则 Align/Container
            // 在有界最大宽度下会撑满整行。alignment 保证文字两轴居中。
            child: UnconstrainedBox(
              child: Container(
                height: 42,
                constraints: const BoxConstraints(minWidth: 112),
                padding: const EdgeInsets.symmetric(horizontal: 24),
                decoration: BoxDecoration(
                  color: p.accent,
                  borderRadius: BorderRadius.circular(999),
                ),
                alignment: Alignment.center,
                child: Text(
                  context.t('home.addDevice'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.45,
                    color: p.onAccent,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 26×13 电池图标：描边 + 按真实百分比填充的内条（读不到电量时整项隐藏）。
class _BatteryPainter extends CustomPainter {
  final Color color;
  final int percent;
  const _BatteryPainter({required this.color, required this.percent});

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 26;
    final sy = size.height / 13;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4 * sx
      ..color = color;
    final fill = Paint()..color = color;

    // 原型 svg viewBox 0 0 28 14：外框 22×11 @ (1,1.5) rx3.2，触点 2.4×4 @ (24.6,5)
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(1 * sx, 1.5 * sy, 22 * sx, 11 * sy),
        Radius.circular(3.2 * sx),
      ),
      stroke,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(24.6 * sx, 5 * sy, 1.4 * sx, 4 * sy),
        Radius.circular(1 * sx),
      ),
      fill,
    );
    final ratio = (percent.clamp(0, 100)) / 100.0;
    if (ratio > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(3.4 * sx, 4 * sy, 18 * sx * ratio, 6 * sy),
          Radius.circular(1 * sx),
        ),
        fill,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _BatteryPainter old) =>
      old.color != color || old.percent != percent;
}

/// 六宫格：清单共用 [KunjingAiEntryGrid.items]，样式 86px / 18 圆角 / 22 图标 / 15 文案。
class _Dock extends StatelessWidget {
  final Palette p;
  const _Dock({required this.p});

  static const items = KunjingAiEntryGrid.items;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: items.length,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        mainAxisExtent: 86,
      ),
      itemBuilder: (context, i) {
        final item = items[i];
        return GestureDetector(
          onTap: () => AppNav.go(context, item.$3),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 14, 10, 0),
            decoration: BoxDecoration(
              color: p.panel2,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.start,
              children: [
                ProtoIconWidget(item.$1, size: 22, color: p.t1),
                const SizedBox(height: 11),
                Text(
                  context.t(item.$2),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    height: 20 / 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.15,
                    color: p.t1,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
