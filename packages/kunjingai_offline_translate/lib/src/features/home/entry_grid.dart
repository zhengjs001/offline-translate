import 'package:flutter/material.dart';

import '../../api/kunjingai_platform.dart';
import '../../api/kunjingai_theme.dart';
import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_widgets.dart';

/// 六宫格入口组件 —— 客户 App 里唯一需要摆的 UI。
///
/// ```dart
/// body: const Padding(
///   padding: EdgeInsets.all(16),
///   child: KunjingAiEntryGrid(),
/// ),
/// ```
///
/// 不传 [onTap] 时点任意一格都由 SDK 自己按默认路由 push 对应页面，
/// 客户一行跳转代码都不用写（[AppNav] 里还带着资源未下载的拦截与「去下载」弹窗）。
///
/// 想让格子融进自己的视觉节奏就传 [onTap] 自己处理，或者调
/// `KunjingAiTranslateKit.configure(grid: KunjingAiGrid(columns: 3, ...))`。
class KunjingAiEntryGrid extends StatelessWidget {
  const KunjingAiEntryGrid({
    super.key,
    this.onTap,
    this.padding = EdgeInsets.zero,
  });

  /// 自定义点击。不传 = SDK 默认路由（推荐，省掉六条跳转分支）。
  final void Function(BuildContext context, String route, int index)? onTap;

  /// 外层内边距。默认 0，由调用方决定放在页面哪个位置。
  final EdgeInsets padding;

  /// 六项内容：图标名、i18n key、路由。
  ///
  /// 顺序即原型顺序，不要按字母或路由重排 —— 用户的主路径是「听译」在第一格。
  /// 首页 `HomePage` 的宫格也读这一份，改这里两边一起动，不会漂移。
  static const items = <(String icon, String labelKey, String route)>[
    ('interpret', 'dock.listen', AppRoutes.listen),
    ('chat', 'dock.face', AppRoutes.face),
    ('keyboard', 'dock.text', AppRoutes.text),
    ('camera', 'dock.camera', AppRoutes.camera),
    ('folder', 'dock.resources', AppRoutes.resources),
    ('clock', 'dock.history', AppRoutes.history),
  ];

  @override
  Widget build(BuildContext context) {
    // 订阅配置：客户在设置页拖动列数 / 取色器时，这里立刻重排重着色，
    // 不需要宿主 setState。
    return KunjingAiThemeBuilder(
      builder: (context, cfg) {
        final p = Tokens.of(context);
        final g = cfg.grid;
        // 一期仅 Android：非 Android 平台不放行，置灰 + 点击提示。
        // 不这样做的话，客户把包加进 iOS 工程能编过，一进页面就
        // MissingPluginException（四个通道 iOS 侧一个都没有）。
        final enabled = KunjingAiPlatform.isSupported;
        final grid = GridView.builder(
          shrinkWrap: true,
          // 显式锁死，避免部分机型上 GridView 被当 primary scroll view 自动套状态栏 inset。
          padding: padding,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: items.length,
          // 用 mainAxisExtent 锁死高度；childAspectRatio 会随卡宽换算，
          // 2 列换 3 列时三行累计漂移 31px。
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: g.columns,
            mainAxisSpacing: g.gap,
            crossAxisSpacing: g.gap,
            mainAxisExtent: g.tileHeight,
          ),
          itemBuilder: (context, i) => _Tile(
            item: items[i],
            index: i,
            palette: p,
            radius: g.radius,
            onTap: onTap,
            enabled: enabled,
          ),
        );
        // 置灰但不改成 IgnorePointer：点了要能弹提示，否则用户以为界面卡死。
        return enabled ? grid : Opacity(opacity: 0.45, child: grid);
      },
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.item,
    required this.index,
    required this.palette,
    required this.radius,
    this.onTap,
    this.enabled = true,
  });

  final (String icon, String labelKey, String route) item;
  final int index;
  final Palette palette;
  final double radius;
  final void Function(BuildContext context, String route, int index)? onTap;

  /// 平台是否在支持范围内（一期只有 Android）。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return GestureDetector(
      onTap: () {
        if (!enabled) {
          showProtoToast(context, context.t('toast.androidOnly'));
          return;
        }
        final custom = onTap;
        if (custom != null) {
          custom(context, item.$3, index);
          return;
        }
        // 默认：交给 AppNav 统一处理（资源门控 + 未保存确认都在这条链上）。
        AppNav.go(context, item.$3);
      },
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 22, 10, 20),
        decoration: BoxDecoration(
          color: p.card,
          border: Border.all(color: p.line),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.start,
          children: [
            ProtoIconWidget(item.$1, size: 26, color: p.t1),
            const SizedBox(height: 12),
            // 行高锁 17px（≈原型浏览器 13px 字实际行盒）；Flutter 默认约 19 会把
            // 99.5 的卡撑溢 1.5px。字号跟随客户刻度，行高按同比例放大。
            Text(
              context.t(item.$2),
              style: TextStyle(
                fontSize: KunjingAiTheme.scale(13),
                height: KunjingAiTheme.scale(17) / KunjingAiTheme.scale(13),
                color: p.t2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
