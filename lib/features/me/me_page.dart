import 'package:flutter/material.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-me：设置列表（外观 / 语言 / 清理缓存 / 关于 / 联系我们），1:1 还原。
/// W4：外观 / 语言 / 清理缓存全交互，状态源 AppState（桩）。
class MePage extends StatelessWidget {
  const MePage({super.key});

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
              SafeArea(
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
                          _Row(icon: 'trash', label: context.t('me.cache'), value: state.cacheSize, p: p, divider: true, onTap: () => _confirmClearCache(context, state)),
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

  Future<void> _confirmClearCache(BuildContext context, AppState state) async {
    final ok = await showDialog<bool>(
      context: context,
      // 遮罩由 ProtoDialog 自身绘制，避免双层叠加。
      barrierColor: Colors.transparent,
      builder: (_) => Material(
        color: Colors.transparent,
        child: ProtoDialog(
          // 原型 L1046-1054：无图标、无副标题，只有标题 + 取消/清除。
          icon: null,
          title: context.t('cache.title'),
          okText: context.t('cache.confirm'),
          onCancel: () => Navigator.of(context).pop(false),
          onOk: () => Navigator.of(context).pop(true),
        ),
      ),
    );
    if (ok == true && context.mounted) {
      state.clearCache();
      showProtoToast(context, context.t('toast.cacheCleared'));
    }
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
