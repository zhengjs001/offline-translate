import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';

import '../../api/kunjingai_config.dart';
import '../../api/kunjingai_theme.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/l10n/app_strings.dart';
import 'proto_icon.dart';

/// 原型 .topnav：返回 + 标题 + 可选右侧连接徽标；padding 52px/16px/10px，背景 panel。
class ProtoTopNav extends StatelessWidget {
  final String title;

  /// **本页自己的路由**（不是「返回要去哪」）。
  ///
  /// 返回一律是出栈 —— 回到哪一页由宿主那次 push 决定，不由我们写死。这个
  /// 字段只用来判「本页有没有未保存内容」，进而决定要不要弹保存确认。
  final String from;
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
    this.from = '',
    this.showConnBadge = false,
    this.connected = true,
    this.onBack,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final mode = KunjingAiTheme.config.value.chrome.topNav;

    // none：整条栏连同 52px 留白一起消失。
    //
    // 客户自己画 AppBar 时这是必选项 —— 否则他们的 AppBar 底下会多出一条
    // 52px 的空白（那 52px 是原型给状态栏和标题留的，客户壳里状态栏已经被
    // 他们的 AppBar 吃掉了）。代价也写清楚：SDK 从此不管顶部安全区，
    // 语音两屏要全屏推时客户得自己套 SafeArea。
    if (mode == KunjingAiTopNav.none) return const SizedBox.shrink();

    final minimal = mode == KunjingAiTopNav.minimal;
    // minimal：留白改「状态栏高度 + 8」。normal 保持原型的固定 52。
    final padTop = minimal ? MediaQuery.paddingOf(context).top + 8 : Tokens.topnavPadTop;

    void handleBack() {
      final back = onBack;
      if (back == null) {
        // 出栈，不指回 /s-home：客户壳里那个路由根本不存在，
        // 原来一点返回就是「Could not find a generator for route」。
        AppNav.back(context, from: from);
      } else {
        // 页面自己负责导航与收尾，这里不能 await：手势回调是同步的，
        // 真正的等待发生在 onBack 内部。
        back();
      }
    }

    // minimal 只留一根细箭头；normal 对齐原型 .phone .topnav .back：
    // 40×40 透明圆形（无底色/无描边）+ 24px 返回箭头，视觉不画圆圈。
    final backVisual = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: handleBack,
      child: minimal
          ? SizedBox(
              width: 32,
              height: 32,
              child: ProtoIconWidget('back', size: 18, color: p.t2),
            )
          : SizedBox(
              width: 40,
              height: 40,
              child: Center(child: ProtoIconWidget('back', size: 24, color: p.t1)),
            ),
    );

    return Container(
      // 原型 .phone .topnav{border-bottom:0} —— 全页顶栏下沿都没有分隔线。
      decoration: minimal
          ? const BoxDecoration(color: Colors.transparent)
          : BoxDecoration(color: p.panel),
      child: Stack(
        children: [
          // 返回键的 48×48 触控热区：左/上各向外扩 8，仍落在顶栏自己的留白内。
          // 放在视觉内容下层：点箭头本身由 backVisual 承接，点外侧留白才落到这层。
          Positioned(
            left: Tokens.topnavPadH - 8,
            top: padTop - 8,
            width: 48,
            height: 48,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: handleBack,
              child: const SizedBox.expand(),
            ),
          ),
          Padding(
            padding: EdgeInsets.only(
              top: padTop,
              left: Tokens.topnavPadH,
              right: Tokens.topnavPadH,
              bottom: Tokens.topnavPadBottom,
            ),
            child: minimal
                ? Row(
                    children: [
                      backVisual,
                      const SizedBox(width: 10),
                      Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: p.t1)),
                      const Spacer(),
                      ?trailing,
                    ],
                  )
                : Stack(
                    alignment: Alignment.center,
                    children: [
                      // 原型 .phone .topnav{justify-content:center}：标题 18 w700 居中。
                      Center(
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: p.t1),
                        ),
                      ),
                      Positioned(
                        left: 0,
                        bottom: 0,
                        child: backVisual,
                      ),
                      if (showConnBadge)
                        Positioned(
                          right: -2,
                          bottom: 8,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ProtoIconWidget('bluetooth', size: 16, color: p.t3),
                              const SizedBox(width: 6),
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  // 原型 .phone .dot-on{background:var(--accent)}
                                  color: connected ? p.accent : const Color(0xFF8B9099),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                connected ? context.t('conn.on') : context.t('conn.off'),
                                style: TextStyle(fontSize: 12, color: p.t2),
                              ),
                            ],
                          ),
                        ),
                      if (trailing != null) Positioned(right: 0, bottom: 0, child: trailing!),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

/// 右滑返回手势：SDK 所有页面统一挂在 [ProtoBackground] 上。
///
/// 为什么用 [Listener] 原始指针事件而不是 [GestureDetector]：
///   * **不参与手势竞技场**，不会抢走历史卡片左滑删除、文本选择等子控件手势；
///   * 只在「明确向右、横向位移占优、超过阈值」时触发一次 [Navigator.maybePop]；
///   * 走 `maybePop` 而不是 `pop`，因此各页 `PopScope` 的离开前收尾（停麦克风 /
///     停播报 / 放相机 / 未保存确认 / 历史多选态退出）与顶栏返回完全一致；
///   * 根页面（栈里没有上一页）`maybePop` 自然返回 false，不会误跳或崩。
///
/// 触发后由 [SlidePageRoute] 的反向转场把页面从左往右滑出，手势方向与动画一致。
class ProtoBackSwipe extends StatelessWidget {
  /// 触发返回所需的最小右滑距离（逻辑像素）。
  static const double minDistance = 64;

  /// 横向位移需明显大于纵向位移，避免竖向滚动误触。
  static const double minHorizontalRatio = 1.2;

  const ProtoBackSwipe({
    super.key,
    required this.child,
    this.edgeOverlay = false,
    this.suppressBackSwipe,
  });

  final Widget child;

  /// 页面内含原生 View（如 WebView 协议页）时原生层会吃掉触摸事件，
  /// 打开此项在左缘叠一条透明手势带，保证从左侧右滑仍能触发返回。
  final bool edgeOverlay;

  /// 调用方要求暂时禁用右滑返回时置 `true`（如翻译记录页删除胶囊展开期间，
  /// 右滑只用于收起卡片、不该返回上一页）。`null` = 不启用，行为与原来一致。
  final ValueListenable<bool>? suppressBackSwipe;

  @override
  Widget build(BuildContext context) {
    if (!edgeOverlay) {
      return _SwipeListener(
        suppressBackSwipe: suppressBackSwipe,
        child: child,
      );
    }
    // 两条手势带各自持有独立指针状态，不能共用同一份 State，否则
    // 两个 translucent Listener 同时收到 down 时会把对方的 in-flight 手势作废。
    return Stack(
      children: [
        _SwipeListener(
          suppressBackSwipe: suppressBackSwipe,
          child: child,
        ),
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: 28,
          child: _SwipeListener(
            suppressBackSwipe: suppressBackSwipe,
            child: const SizedBox.expand(),
          ),
        ),
      ],
    );
  }
}

class _SwipeListener extends StatefulWidget {
  const _SwipeListener({required this.child, this.suppressBackSwipe});
  final Widget child;
  final ValueListenable<bool>? suppressBackSwipe;

  @override
  State<_SwipeListener> createState() => _SwipeListenerState();
}

class _SwipeListenerState extends State<_SwipeListener> {
  int? _pointer;
  Offset? _start;
  bool _cancelled = false;

  bool get _suppressed => widget.suppressBackSwipe?.value ?? false;

  void _onDown(PointerDownEvent e) {
    // 多指 / 鼠标右键不参与；已有在途手势时直接作废，避免误判。
    if (e.kind == PointerDeviceKind.mouse && e.buttons != kPrimaryButton) {
      _cancelled = true;
      return;
    }
    if (_pointer != null) {
      _cancelled = true;
      return;
    }
    // 调用方要求暂停右滑返回（删除胶囊展开中）：这次按下不作数。
    if (_suppressed) return;
    _pointer = e.pointer;
    _start = e.localPosition;
    _cancelled = false;
  }

  void _onMove(PointerMoveEvent e) {
    final start = _start;
    if (e.pointer != _pointer || start == null || _cancelled) return;
    // 按下后才进入抑制态（卡片正在左滑展开 / 展开态切换）也要立刻放弃。
    if (_suppressed) {
      _reset();
      return;
    }

    final dx = e.localPosition.dx - start.dx;
    final dy = e.localPosition.dy - start.dy;
    // 左滑交给子控件（历史左滑删除等）；竖向滚动直接放弃本次手势。
    if (dx < -16 || (dy.abs() > 24 && dy.abs() > dx)) {
      _reset();
      return;
    }
    if (dx >= ProtoBackSwipe.minDistance &&
        dx > dy.abs() * ProtoBackSwipe.minHorizontalRatio) {
      _reset();
      Navigator.maybePop(context);
    }
  }

  void _onEnd(PointerEvent e) {
    if (e.pointer == _pointer) _reset();
  }

  void _reset() {
    _pointer = null;
    _start = null;
    _cancelled = false;
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      // translucent：连 Scaffold 透明背景区也能收到指针，且不阻挡子控件命中。
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onEnd,
      onPointerCancel: _onEnd,
      child: widget.child,
    );
  }
}

/// 页面背景：客户配了 `KunjingAiPalette.bgGradient` 时，在页面底下铺一整屏
/// 顶 → 底渐变；没配就原样返回（Scaffold 照旧吃宿主背景色）。
///
/// 为什么用 `DecoratedBox` 包 Scaffold 而不是给 Scaffold 设 backgroundColor：
/// Scaffold 只吃纯色，渐变只能画在它下面；这里把内层 Scaffold 的背景临时置透明，
/// 渐变才透得出来。没配渐变时整棵树与原来完全一样（golden 零像素变化）。
///
/// 同时作为全站右滑返回手势的统一挂载点（见 [ProtoBackSwipe]）。
class ProtoBackground extends StatelessWidget {
  const ProtoBackground({super.key, required this.child, this.suppressBackSwipe});

  final Widget child;

  /// 透传给 [ProtoBackSwipe.suppressBackSwipe]：页面有子手势占着右滑时
  /// （如翻译记录页删除胶囊展开），暂时禁用右滑返回。
  final ValueListenable<bool>? suppressBackSwipe;

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final gradient = p.bgLinearGradient;
    final Widget body = gradient == null
        ? child
        : DecoratedBox(
            decoration: BoxDecoration(color: p.bg, gradient: gradient),
            child: Theme(
              data: Theme.of(context).copyWith(scaffoldBackgroundColor: Colors.transparent),
              child: child,
            ),
          );
    return ProtoBackSwipe(suppressBackSwipe: suppressBackSwipe, child: body);
  }
}
