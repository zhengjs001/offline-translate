import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/app_wipe.dart';
import '../../core/l10n/app_strings.dart';
import '../../engine/tts/tts_service.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';

/// 高保真原型 s-me：设置列表（外观 / 语言 / 清理缓存 / 关于 / 联系我们），1:1 还原。
///
/// 「清理缓存」在这里的语义是**清空全部应用数据**：文件 + 偏好 + 同意状态，
/// 效果等同重新装一次 APK。原来它只把内存里一个写死的 24.8 归零，
/// 一个字节都没删。
class MePage extends StatefulWidget {
  const MePage({super.key});

  @override
  State<MePage> createState() => _MePageState();
}

class _MePageState extends State<MePage> {
  /// 测量超时用的 Timer。
  ///
  /// 刻意不用 `Future.timeout`：它内部那个 Timer 不可取消，页面退出后还挂在
  /// 测试框架的 pending timer 列表里（widget 测试直接报 `!timersPending`）。
  /// 自己持有 Timer 就能在 [dispose] 里收掉。
  Timer? _measureTimeout;

  @override
  void initState() {
    super.initState();
    // 测量要 IO；initState 里不能依赖 InheritedWidget，推到下一帧再做。
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  @override
  void dispose() {
    _measureTimeout?.cancel();
    _measureTimeout = null;
    super.dispose();
  }

  /// 把真实占用写回状态，让「清理缓存」那行显示的不是编出来的数字。
  ///
  /// 必须带超时：平台通道在某些 ROM / 测试宿主上**不会报错，而是永不回包**
  /// （unregistered channel 的行为）。不加这道兜底，「清理缓存」点了会像死机
  /// 一样毫无反应 —— 因为弹窗前要先测一次大小。
  Future<void> _measure() async {
    final done = Completer<int>();
    _measureTimeout?.cancel();
    _measureTimeout = Timer(const Duration(seconds: 3), () {
      if (!done.isCompleted) done.complete(0);
    });
    AppWipe.measureBytes().then(
      (b) {
        if (!done.isCompleted) done.complete(b);
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete(0);
      },
    );
    final bytes = await done.future;
    _measureTimeout?.cancel();
    _measureTimeout = null;
    if (!mounted) return;
    AppScope.of(context).setDataBytes(bytes);
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);

    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final themeLabel = state.themeMode == ThemeMode.dark ? context.t('theme.dark') : context.t('theme.light');
        final langLabel = switch (state.appLang) {
          AppLang.en => context.t('langApp.en'),
          AppLang.zh => context.t('langApp.zh'),
          AppLang.follow => context.t('langApp.follow'),
        };
        return Scaffold(
          body: Stack(
            // 必须 expand：否则 Stack 缩到设置列表内容高度，Tab 栏悬空。
            fit: StackFit.expand,
            children: [
              // 同首页：56 已含状态栏区域，关闭 SafeArea 的 top inset 避免二次叠加。
              SafeArea(
                top: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(top: 56, bottom: 96),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                    child: Container(
                      decoration: BoxDecoration(
                        color: p.card,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(Tokens.r),
                      ),
                      child: Column(
                        children: [
                          _Row(icon: 'palette', label: context.t('me.theme'), value: themeLabel, p: p, divider: true, onTap: () => _pickTheme(context, state)),
                          _Row(icon: 'globe', label: context.t('me.language'), value: langLabel, p: p, divider: true, onTap: () => _pickAppLang(context, state)),
                          _Row(icon: 'trash', label: context.t('me.cache'), value: state.cacheSize, p: p, divider: true, onTap: () => _confirmClearCache(state)),
                          _Row(icon: 'doc', label: context.t('me.about'), p: p, divider: true, onTap: () => AppNav.go(context, AppRoutes.about)),
                          _Row(icon: 'mail', label: context.t('me.contact'), p: p, onTap: () => AppNav.go(context, AppRoutes.contact)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const ProtoTabBar(currentIndex: 2),
            ],
          ),
        );
      },
    );
  }

  Future<void> _pickTheme(BuildContext context, AppState state) async {
    final isDark = state.themeMode == ThemeMode.dark;
    final picked = await showDialog<int>(
      context: context,
      // 遮罩由 ProtoSheet 自身绘制，避免双层叠加。
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        // showDialog 路由缺 Material 祖先时，部分 Android 机型会给 Text 套上
        // 平台默认 textAppearance（纯黄下划线），显式透明 Material 消除。
        color: Colors.transparent,
        child: ProtoSheet(
          title: context.t('theme.sheet'),
          options: [(context.t('theme.light'), !isDark), (context.t('theme.dark'), isDark)],
          onSelected: (i) => Navigator.of(context).pop(i),
        ),
      ),
    );
    if (picked != null && context.mounted) {
      state.setTheme(picked == 1 ? ThemeMode.dark : ThemeMode.light);
    }
  }

  Future<void> _pickAppLang(BuildContext context, AppState state) async {
    final picked = await showDialog<int>(
      context: context,
      // 遮罩由 ProtoSheet 自身绘制，避免双层叠加。
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        color: Colors.transparent,
        child: ProtoSheet(
          title: context.t('me.langSheet'),
          options: [
            (context.t('langApp.follow'), state.appLang == AppLang.follow),
            (context.t('langApp.zh'), state.appLang == AppLang.zh),
            (context.t('langApp.en'), state.appLang == AppLang.en),
          ],
          onSelected: (i) => Navigator.of(context).pop(i),
        ),
      ),
    );
    if (picked != null && context.mounted) {
      state.setAppLang(switch (picked) {
        1 => AppLang.zh,
        2 => AppLang.en,
        _ => AppLang.follow,
      });
    }
  }

  /// 用 State 自己的 context，不再从外面传：`await` 之后那个参数 context
  /// 可能已经失效，而 State.context 有 mounted 兜着。
  Future<void> _confirmClearCache(AppState state) async {
    // 打开前重新测一次：用户可能刚下完模型，页面上还是旧数字。
    await _measure();
    if (!mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      // 遮罩由 ProtoDialog 自身绘制，避免双层叠加。
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        color: Colors.transparent,
        child: ProtoDialog(
          // 原型 L1046-1054：无图标。但这里必须补一句副标题 ——
          // 这一步会连 1.1 GB 的模型一起删掉，不写清楚等于骗人。
          icon: null,
          title: context.t('cache.title'),
          subtitle: context.t('cache.warn'),
          okText: context.t('cache.confirm'),
          onCancel: () => Navigator.of(context).pop(false),
          onOk: () => Navigator.of(context).pop(true),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await _wipeAll(state);
  }

  /// 真正把数据删干净，并回到「刚装好」的状态。
  ///
  /// 顺序不能乱：先停播报（播放器握着音频文件，后台删掉会被它重新写出来），
  /// 再删文件，最后清偏好与内存状态。
  Future<void> _wipeAll(AppState state) async {
    final nav = Navigator.of(context);
    await TtsService.instance.stop();
    // 1.1 GB 的模型可能要删好几秒；通道异常时也不能把用户永久挂在这一页。
    await AppWipe.wipeFiles().timeout(
      const Duration(seconds: 30),
      onTimeout: () => 0,
    );
    await state.wipeAll();
    if (!mounted) return;
    // 回到同意页：栈里其他页面全部丢弃，否则首页 / 资源页还留着刚才的内存状态。
    // 用户看到的就是「重新打开 App」——协议要重新同意、模型要重新下载。
    nav.pushNamedAndRemoveUntil(AppRoutes.consent, (route) => false);
  }
}

class _Row extends StatelessWidget {
  final String icon, label;
  final String? value;
  final Palette p;
  final bool divider;
  final VoidCallback onTap;
  const _Row({required this.icon, required this.label, this.value, required this.p, this.divider = false, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 15),
        decoration: BoxDecoration(
          // 原型 .row+.row 才有一条分隔线，最后一行无底边。
          border: divider ? Border(bottom: BorderSide(color: p.line)) : null,
        ),
        child: Row(
          children: [
            ProtoIconWidget(icon, size: 20, color: p.t2),
            const SizedBox(width: 12),
            Expanded(child: Text(label, style: TextStyle(fontSize: 13.5, color: p.t1))),
            if (value != null) Text(value!, style: TextStyle(fontSize: 12, color: p.t2)),
            const SizedBox(width: 12),
            ProtoIconWidget('chev', size: 14, color: p.t3),
          ],
        ),
      ),
    );
  }
}
