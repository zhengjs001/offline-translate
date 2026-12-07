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
        // 按**逐项能力**判定，不再整块置灰。
        //
        // M1 之前是「非 Android 全灰 + 弹『仅支持 Android』」。现在 iOS 有原生
        // 实现、文字/拍照走 ML Kit 的 iOS pod 本来就能用，整块置灰反而把能用
        // 的功能一起关掉了。语音两屏另由 `KunjingAiPlatform.voiceSupported` 把关
        // ——那个开关是给宿主用的，不依赖任何原生通道。
        final platformOk = KunjingAiPlatform.isSupported;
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
          itemBuilder: (context, i) {
            final route = items[i].$3;
            // null = 可点；非 null = 点了要弹这个 key。
            final String? blockKey = !platformOk
                ? 'toast.androidOnly'
                : (_isVoiceRoute(route) && !KunjingAiPlatform.voiceSupported)
                    ? 'toast.iosAdapting'
                    : null;
            return _Tile(
              item: items[i],
              index: i,
              palette: p,
              radius: g.radius,
              onTap: onTap,
              blockKey: blockKey,
            );
          },
        );
        // 置灰但不改成 IgnorePointer：点了要能弹提示，否则用户以为界面卡死。
        return grid;
      },
    );
  }

  /// 语音两屏（同传 / 面对面）。
  static bool _isVoiceRoute(String route) => route == AppRoutes.listen || route == AppRoutes.face;
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.item,
    required this.index,
    required this.palette,
    required this.radius,
    this.onTap,
    this.blockKey,
  });

  final (String icon, String labelKey, String route) item;
  final int index;
  final Palette palette;
  final double radius;
  final void Function(BuildContext context, String route, int index)? onTap;

  /// 不可点的原因（i18n key）；null = 可点。
  ///
  /// 用「原因」而不是布尔，是因为两种不可点的说法完全不同：
  /// 平台压根没有实现 vs 平台有实现但这个功能还在适配。混成一句布尔，
  /// iOS 包上就会继续显示「仅支持 Android」—— 审核最容易揪住的一句话。
  final String? blockKey;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final blocked = blockKey != null;
    return Opacity(
      opacity: blocked ? 0.45 : 1,
      child: GestureDetector(
        onTap: () {
          if (blocked) {
            showProtoToast(context, context.t(blockKey!));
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
      ),
    );
  }
}
