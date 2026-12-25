import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

/// 界面语言：整页单选列表（跟随系统 + 14 种语言）。
///
/// 行样式对齐拍问的语言列表：左「当前界面语言下的语言名」、右「本族语写法」、
/// 最右单选圈（选中 = 主色粗圈）。点行即刻切换，页面文案随宿主 locale 重建。
class LanguagePage extends StatelessWidget {
  const LanguagePage({super.key});

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final state = AppScope.of(context);
    return ProtoBackSwipe(
      child: AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        return Scaffold(
          body: SafeArea(
            top: false,
            child: Column(
              children: [
                ProtoTopNav(
                  title: context.t('me.uiLangTitle'),
                  onBack: () async {
                    if (Navigator.of(context).canPop()) Navigator.of(context).pop();
                  },
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom + 16),
                    children: [
                      for (final lang in AppLang.values)
                        _LangRow(
                          label: context.t('langApp.${lang.key}'),
                          nativeName: lang.nativeName,
                          selected: state.appLang == lang,
                          p: p,
                          onTap: () => state.setAppLang(lang),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
      ),
    );
  }
}

class _LangRow extends StatelessWidget {
  const _LangRow({
    required this.label,
    required this.nativeName,
    required this.selected,
    required this.p,
    required this.onTap,
  });

  final String label;
  final String nativeName;
  final bool selected;
  final Palette p;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: p.line, width: 0.6)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(fontSize: 16, color: p.t1),
              ),
            ),
            if (nativeName.isNotEmpty)
              Text(
                nativeName,
                style: TextStyle(fontSize: 16, color: p.t2),
              ),
            const SizedBox(width: 12),
            Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? p.accent : p.t3,
                  width: selected ? 6 : 1.2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
