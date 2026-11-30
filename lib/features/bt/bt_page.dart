import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-bt：模拟系统蓝牙设置页，1:1 还原。
/// 注意：此页为系统模拟页，配色固定浅灰（#F2F3F5 / #fff），不随 App 主题。
class BtPage extends StatefulWidget {
  const BtPage({super.key});

  @override
  State<BtPage> createState() => _BtPageState();
}

class _BtPageState extends State<BtPage> {
  // 原型 L932：开关初始关闭；L941：关闭时设备列表 #btDevices.off。
  bool _btOn = false;

  static const devices = [
    ('bluetooth', 'ERAZER XP1-BOX', false),
    ('headset', 'i96', true),
    ('headset', 'iSUPER SOUND TIV Swim 2', true),
    ('headset', 'L10 Air', true),
    ('phone', 'OPPO A11n', false),
    ('headset', 'SG10', true),
  ];

  @override
  Widget build(BuildContext context) {
    const bg = Color(0xFFF2F3F5);
    const ink = Color(0xFF1A1C1E);
    const sub = Color(0xFF8B9099);
    const card = Colors.white;
    const divider = Color(0xFFF0F1F3);
    const link = Color(0xFF2E7CF6);

    return Scaffold(
      backgroundColor: bg,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 30),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    GestureDetector(
                      onTap: () => AppNav.go(context, AppRoutes.home, replacement: true),
                      child: const SizedBox(width: 38, height: 38, child: ProtoIconWidget('back', size: 20, color: ink)),
                    ),
                    const SizedBox(width: 38, height: 38, child: ProtoIconWidget('info', size: 20, color: ink)),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 6, bottom: 18),
                    child: Text(context.t('bt.bluetooth'), style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700, color: ink)),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Container(
                  decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(18)),
                  child: Column(
                    children: [
                      _Row(
                        icon: null,
                        title: context.t('bt.bluetooth'),
                        trailing: GestureDetector(
                          onTap: () {
                            setState(() => _btOn = !_btOn);
                            if (!_btOn) {
                              // 原型 L1403：关闭即断开设备并提示。
                              AppScope.of(context).disconnectDevice();
                              showProtoToast(context, context.t('toast.btOff'));
                            }
                          },
                          // 原型 L534-537：52x30 / 蓝 #2E7CF6 / 灰 #D3D7DC / knob 24。
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            width: 52,
                            height: 30,
                            decoration: BoxDecoration(
                              color: _btOn ? const Color(0xFF2E7CF6) : const Color(0xFFD3D7DC),
                              borderRadius: BorderRadius.circular(99),
                            ),
                            child: AnimatedAlign(
                              duration: const Duration(milliseconds: 200),
                              alignment: _btOn ? Alignment.centerRight : Alignment.centerLeft,
                              child: Container(
                                width: 24,
                                height: 24,
                                margin: const EdgeInsets.symmetric(horizontal: 3),
                                decoration: const BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                  boxShadow: [BoxShadow(color: Color(0x40000000), blurRadius: 3, offset: Offset(0, 1))],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      _Row(title: context.t('bt.name'), subtitle: context.t('bt.myDevice'), chevron: true, ink: ink, sub: sub, divider: divider),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 18, bottom: 10, left: 20),
                child: Align(alignment: Alignment.centerLeft, child: Text(context.t('bt.savedGroup'), style: TextStyle(fontSize: 13, color: sub))),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                // 原型 L941 / L538：蓝牙关闭时设备列表 opacity .4。
                child: Opacity(
                  opacity: _btOn ? 1 : 0.4,
                  child: Container(
                    decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(18)),
                    child: Column(
                      children: [
                        for (final d in devices)
                          _Row(
                            icon: d.$1,
                            iconColor: d.$3 ? link : const Color(0xFF5A6168),
                            title: d.$2,
                            subtitle: context.t('bt.saved'),
                            chevron: true,
                            ink: ink,
                            sub: sub,
                            divider: divider,
                            onTap: () {
                              if (!_btOn) {
                                showProtoToast(context, context.t('toast.btOnFirst'));
                                return;
                              }
                              AppScope.of(context).connectDevice();
                              showProtoToast(context, context.t('toast.connected', {'x': d.$2}));
                              // 原型 L1411-1413：连接成功提示后 600ms 回首页。
                              final navigator = Navigator.of(context);
                              Future.delayed(const Duration(milliseconds: 600), () {
                                if (mounted) navigator.pushReplacementNamed(AppRoutes.home);
                              });
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  final String? icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final bool chevron;
  final Widget? trailing;
  final Color ink, sub, divider;
  final VoidCallback? onTap;

  const _Row({
    this.icon,
    this.iconColor,
    required this.title,
    this.subtitle,
    this.chevron = false,
    this.trailing,
    this.ink = const Color(0xFF1A1C1E),
    this.sub = const Color(0xFF8B9099),
    this.divider = const Color(0xFFF0F1F3),
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final row = Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: divider))),
      child: Row(
        children: [
          if (icon != null) ...[
            Container(width: 34, height: 34, decoration: BoxDecoration(color: const Color(0xFFF2F3F5), borderRadius: BorderRadius.circular(10)), child: ProtoIconWidget(icon!, size: 18, color: iconColor)),
            const SizedBox(width: 14),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 15.5, color: ink)),
                if (subtitle != null) ...[const SizedBox(height: 3), Text(subtitle!, style: TextStyle(fontSize: 13, color: sub))],
              ],
            ),
          ),
          ...? (trailing == null ? null : <Widget>[trailing!]),
          if (chevron) ProtoIconWidget('chev', size: 14, color: const Color(0xFFC2C7CD)),
        ],
      ),
    );
    return onTap == null
        ? row
        : GestureDetector(onTap: onTap, behavior: HitTestBehavior.opaque, child: row);
  }
}
