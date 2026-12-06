import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';
import '../../app/host_routes.dart';

/// 译了么的三格底栏（首页 / 白噪音 / 我的）。
///
/// 原先这是 SDK 里的 `ProtoTabBar`。把它搬到宿主侧的原因是它**只对自家 App 成立**：
/// 客户拿到 SDK 后要的是「把六宫格嵌进我自己的 App」，不需要别人的 Tab 结构；
/// 更不该让客户在 SDK 里看到一个通向「白噪音」的入口。
///
/// 跳转仍然走 `AppNav.go`：它先查 SDK 的页面表，查不到就回落宿主的命名路由 ——
/// 这三个路由（`/s-home` 除外）现在都由宿主的 `AppRouter` 提供。
///
/// 视觉是 1:1 复刻原型的 `.tabbar`（高 76、选中主色、顶部 1px 分隔线），
/// 色值仍取 SDK 的 `Tokens.of(context)`，所以换客户色板时它跟着变。
class AppTabBar extends StatelessWidget {
  /// 0 首页 / 1 白噪音 / 2 我的。
  final int currentIndex;

  const AppTabBar({super.key, required this.currentIndex});

  // label 存 i18n key，渲染时由 context.t() 取当前界面语言。
  static const _tabs = [
    ('home', 'dock.home', AppRoutes.home),
    ('noise', 'dock.noise', HostRoutes.noise),
    ('me', 'dock.me', HostRoutes.me),
  ];

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 有系统手势/导航栏的机型 viewPadding.bottom > 0，若贴屏幕物理底会被导航条
    // 遮住文字。把 inset 计入栏高、内容整体上移，背景仍延伸到屏幕底。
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

  const _TabItem({
    required this.icon,
    required this.label,
    required this.route,
    required this.selected,
  });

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
          Text(
            context.t(label),
            style: TextStyle(fontSize: 10.5, color: selected ? p.accent : p.t3),
          ),
        ],
      ),
    );
  }
}

/// 给某个页面套上底栏。
///
/// 页面自己都是 `Scaffold + Stack(fit: expand)` 且底部留了 96 的高度
/// （`Tokens.bodyHasTabBottom`），所以这里只叠一层 `Positioned` 就对齐了。
///
/// **外面那层 `Material` 不是装饰**：底栏原来活在页面的 `Scaffold` 里，搬到
/// Stack 之后就没有 Material 祖先了 —— `Text` 会退化成带黄色下划线的调试样式
/// （golden 里一眼能看到三行黄线）。透明 Material 只补祖先，不改配色。
Widget withAppTabBar(Widget page, int index) {
  return Material(
    type: MaterialType.transparency,
    child: Stack(
      fit: StackFit.expand,
      children: [page, AppTabBar(currentIndex: index)],
    ),
  );
}
