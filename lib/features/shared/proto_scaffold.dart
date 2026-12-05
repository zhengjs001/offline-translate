import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/l10n/app_strings.dart';
import 'proto_icon.dart';

/// 原型 .topnav：返回 + 标题 + 可选右侧连接徽标；padding 52px/16px/10px，背景 panel。
class ProtoTopNav extends StatelessWidget {
  final String title;
  /// 默认返回要去的路由。传了 [onBack] 时用不到，可以省略。
  final String routeName;
  final bool showConnBadge;
  final bool connected;

  /// 覆盖默认返回行为。
  ///
  /// 听译页离开前要先停麦克风（否则保存确认框浮在上面，麦克风还在采，
  /// 用户对着框说话会被录进去），这类「离开前先收尾」的页面用它接管返回。
  /// 传了就必须自己完成导航。
  final Future<void> Function()? onBack;

  /// 右侧操作位（与左侧返回按钮同一套 32×32 尺寸）。
  ///
  /// 目前只有记录详情页用它放垃圾桶。与 [showConnBadge] 二选一：两者都占右端，
  /// 同时传会挤在一起。
  final Widget? trailing;

  const ProtoTopNav({
    super.key,
    required this.title,
    this.routeName = '',
    this.showConnBadge = false,
    this.connected = true,
    this.onBack,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Container(
      padding: const EdgeInsets.only(
        top: Tokens.topnavPadTop,
        left: Tokens.topnavPadH,
        right: Tokens.topnavPadH,
        bottom: Tokens.topnavPadBottom,
      ),
      decoration: BoxDecoration(color: p.panel, border: Border(bottom: BorderSide(color: p.line))),
      child: Row(
        children: [
          GestureDetector(
            onTap: () {
              final back = onBack;
              if (back == null) {
                AppNav.go(context, routeName, replacement: true);
              } else {
                // 页面自己负责导航与收尾，这里不能 await：手势回调是同步的，
                // 真正的等待发生在 onBack 内部。
                back();
              }
            },
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                // 原型 L122：background:rgba(255,255,255,.05)
                color: Tokens.white05,
                border: Border.all(color: p.line),
                borderRadius: BorderRadius.circular(10),
              ),
              child: ProtoIconWidget('back', size: 18, color: p.t2),
            ),
          ),
          const SizedBox(width: 10),
          Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: p.t1)),
          // 无条件 Spacer：没有右侧内容时它只占住剩余宽度的空白，
          // 视觉与原来自动靠左一致；有内容时才把内容顶到右端。
          const Spacer(),
          if (showConnBadge) ...[
            ProtoIconWidget('bluetooth', size: 16, color: p.t3),
            const SizedBox(width: 6),
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: connected ? Tokens.ok : const Color(0xFF8B9099),
              ),
            ),
            const SizedBox(width: 6),
            Text(connected ? context.t('conn.on') : context.t('conn.off'), style: TextStyle(fontSize: 11, color: connected ? p.t2 : p.t3)),
          ],
          ?trailing,
        ],
      ),
    );
  }
}

/// 原型 .tabbar：三 Tab（首页 / 白噪音 / 我的），高 76，选中主色。
class ProtoTabBar extends StatelessWidget {
  final int currentIndex; // 0 home / 1 noise / 2 me
  const ProtoTabBar({super.key, required this.currentIndex});

  // label 存 i18n key，渲染时由 context.t() 取当前界面语言。
  static const _tabs = [
    ('home', 'dock.home', AppRoutes.home),
    ('noise', 'dock.noise', AppRoutes.noise),
    ('me', 'dock.me', AppRoutes.me),
  ];

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 有系统手势/导航栏的机型（如 Redmi K80）viewPadding.bottom > 0，
    // 若 Tab 栏贴屏幕物理底会被系统导航条遮住文字。把 inset 计入栏高、
    // 内容整体上移，背景仍延伸到屏幕底；无导航机型 inset=0 时不改变外观。
    final bottomInset = MediaQuery.of(context).viewPadding.bottom;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        height: Tokens.tabbarHeight + bottomInset,
        decoration: BoxDecoration(
          color: p.panel,
          border: Border(top: BorderSide(color: p.line)),
        ),
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: Row(
            children: [
              for (var i = 0; i < _tabs.length; i++)
                Expanded(
                  child: _TabItem(
                    icon: _tabs[i].$1,
                    label: _tabs[i].$2,
                    route: _tabs[i].$3,
                    selected: i == currentIndex,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TabItem extends StatelessWidget {
  final String icon, label, route;
  final bool selected;
  const _TabItem({required this.icon, required this.label, required this.route, required this.selected});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return GestureDetector(
      onTap: () => AppNav.go(context, route, replacement: true),
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          // 原型 L252 padding9 + L254 tab padding4 => 图标顶部距栏顶 13px
          const SizedBox(height: 13),
          ProtoIconWidget(icon, size: 22, color: selected ? p.accent : p.t3),
          const SizedBox(height: 4),
          Text(context.t(label), style: TextStyle(fontSize: 10.5, color: selected ? p.accent : p.t3)),
        ],
      ),
    );
  }
}
