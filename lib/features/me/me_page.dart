import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';
import '../noise/noise_controller.dart';
import '../shell/app_tab_bar.dart';
import '../../app/host_routes.dart';
import 'language_page.dart';

/// 高保真原型 s-me（12-25 改版）：居中标题「我的」+「通用 / 服务与支持」两组。
///
/// 浅色：透明底列表 + 组间细分隔线；深色：每行独立大圆角磁贴（panel-2）。
/// 「清理缓存」按 Q3 改为**真缓存清理**：只清 temp / cache（临时文件、日志、缓存），
/// 保留模型（support/models）、翻译记录与偏好；清完数值归 0 并 toast「缓存已清理」。
class MePage extends StatefulWidget {
  const MePage({super.key});

  @override
  State<MePage> createState() => _MePageState();
}

class _MePageState extends State<MePage> {
  /// 测量超时用的 Timer（不可用 `Future.timeout`：其内部 Timer 不可取消，
  /// 页面退出后会挂在测试框架的 pending timer 列表里）。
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

  /// 把真实缓存占用写回状态，让「清理缓存」那行显示的不是编出来的数字。
  ///
  /// 必须带超时：平台通道在某些 ROM / 测试宿主上不会报错而是永不回包。
  Future<void> _measure() async {
    final done = Completer<int>();
    _measureTimeout?.cancel();
    _measureTimeout = Timer(const Duration(seconds: 3), () {
      if (!done.isCompleted) done.complete(0);
    });
    AppWipe.measureCacheBytes().then(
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
    final dark = Theme.of(context).brightness == Brightness.dark;

    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final themeLabel =
            state.themeMode == ThemeMode.dark ? context.t('theme.dark') : context.t('theme.light');
        final langLabel = context.t('langApp.${state.appLang.key}');
        return Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              // 原型 .me-body{padding:56px 22px 96px}：56 已含状态栏区域，不叠 SafeArea.top
              SafeArea(
                top: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(top: 56, bottom: 96),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2, bottom: 14),
                          child: Text(
                            context.t('dock.me'),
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
                        _Group(
                          title: context.t('me.sec.common'),
                          p: p,
                          dark: dark,
                          children: [
                            _Row(
                              icon: 'palette',
                              label: context.t('me.theme'),
                              value: themeLabel,
                              p: p,
                              dark: dark,
                              onTap: () => _pickTheme(context, state),
                            ),
                            _Row(
                              icon: 'globe',
                              label: context.t('me.language'),
                              value: langLabel,
                              p: p,
                              dark: dark,
                              onTap: () => _openLangPage(context),
                            ),
                            _Row(
                              icon: 'trash',
                              label: context.t('me.cache'),
                              value: state.cacheSize,
                              p: p,
                              dark: dark,
                              onTap: () => _confirmClearCache(state),
                            ),
                          ],
                        ),
                        _Group(
                          title: context.t('me.sec.support'),
                          p: p,
                          dark: dark,
                          isFirst: false,
                          children: [
                            _Row(
                              icon: 'doc',
                              label: context.t('me.about'),
                              p: p,
                              dark: dark,
                              onTap: () => AppNav.go(context, HostRoutes.about),
                            ),
                            _Row(
                              icon: 'mail',
                              label: context.t('me.contact'),
                              p: p,
                              dark: dark,
                              onTap: () => AppNav.go(context, HostRoutes.contact),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const AppTabBar(currentIndex: 2),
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

  /// 打开「界面语言」整页列表（14 种语言 + 跟随系统，单选圈样式；Q2 保持整页）。
  Future<void> _openLangPage(BuildContext context) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const LanguagePage()),
    );
  }

  Future<void> _confirmClearCache(AppState state) async {
    // 打开前重新测一次：用户可能刚产生新的缓存，页面上还是旧数字。
    await _measure();
    if (!mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        color: Colors.transparent,
        child: ProtoDialog(
          icon: null,
          title: context.t('cache.title'),
          okText: context.t('cache.confirm'),
          onCancel: () => Navigator.of(context).pop(false),
          onOk: () => Navigator.of(context).pop(true),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await _clearCache(state);
  }

  /// 真缓存清理：只清 temp / cache（临时文件、日志、缓存），保留模型与历史。
  Future<void> _clearCache(AppState state) async {
    // 播放器可能正握着临时音频 / 写缓存，先停白噪音与播报再删。
    NoiseScope.maybeOf(context)?.stop();
    await TtsService.instance.stop();
    // 只清临时 / 缓存目录，没有 GB 级模型要删；通道不回包时 5s 兜底即可。
    await AppWipe.clearCacheFiles().timeout(
      const Duration(seconds: 5),
      onTimeout: () => 0,
    );
    if (!mounted) return;
    state.setDataBytes(0);
    showProtoToast(context, context.t('toast.cacheCleared'));
  }
}

/// 一组：组头（13 t2）+ 行列表。浅色第二组带顶部分隔线；深色组间留白不加线。
class _Group extends StatelessWidget {
  final String title;
  final Palette p;
  final bool dark;
  final bool isFirst;
  final List<Widget> children;
  const _Group({
    required this.title,
    required this.p,
    required this.dark,
    this.isFirst = true,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0 && dark) rows.add(const SizedBox(height: 12));
      rows.add(children[i]);
    }
    return Container(
      decoration: BoxDecoration(
        border: (!isFirst && !dark)
            ? Border(top: BorderSide(color: p.line))
            : null,
      ),
      margin: EdgeInsets.only(top: isFirst ? 0 : 18),
      padding: EdgeInsets.only(top: isFirst ? 0 : (dark ? 2 : 16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(12, isFirst ? 6 : 4, 12, 8),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                height: 1.3,
                fontWeight: FontWeight.w400,
                letterSpacing: 0.13,
                color: p.t2,
              ),
            ),
          ),
          ...rows,
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  final String icon, label;
  final String? value;
  final Palette p;
  final bool dark;
  final VoidCallback onTap;
  const _Row({
    required this.icon,
    required this.label,
    this.value,
    required this.p,
    required this.dark,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: dark ? 20 : 10, vertical: dark ? 20 : 15),
        decoration: dark
            ? BoxDecoration(
                color: p.panel2,
                borderRadius: BorderRadius.circular(24),
              )
            : null,
        child: Row(
          children: [
            ProtoIconWidget(icon, size: 24, color: p.t1),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 16,
                  height: 1.35,
                  fontWeight: FontWeight.w500,
                  color: p.t1,
                ),
              ),
            ),
            if (value != null) ...[
              Text(value!, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w400, color: p.t2)),
              const SizedBox(width: 4),
            ],
            ProtoIconWidget('chev', size: 16, color: p.t3),
          ],
        ),
      ),
    );
  }
}
