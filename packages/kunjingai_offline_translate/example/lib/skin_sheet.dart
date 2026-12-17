import 'package:flutter/material.dart';

import 'skins.dart';

/// 「换客户外观」底部弹窗 —— demo 附加件。
///
/// 入口在首页 AppBar 的 palette 图标上。选中即**立刻生效并关弹窗**：
/// 这是看效果的工具，不是设置页，多一次「确定」只是多一步。
Future<void> showSkinSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    // 默认弹窗最高只给 9/16 屏，三个 ListTile + 说明在 600 高的设备上溢出 4px。
    // 开 scrollControlled 让它按内容长高（最大全屏），外面再套一层滚动兜底 ——
    // 大字号 + 小屏时不会裁掉最后一项。
    isScrollControlled: true,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: ValueListenableBuilder<DemoSkin>(
          valueListenable: currentSkin,
          builder: (context, active, _) {
            final theme = Theme.of(context);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 2),
                  child: Text(
                    '换客户外观',
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    '四套外观（SDK 默认 + 3 个客户样本）。切完再点任意一格进去看 —— 深色客户'
                    '连卡片、弹窗、文字三级都跟着变，不只是把主色换掉。',
                    style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
                  ),
                ),
                for (final skin in demoSkins)
                  _SkinTile(
                    skin: skin,
                    selected: identical(skin, active),
                    onTap: () {
                      useSkin(skin);
                      Navigator.of(sheetContext).pop();
                    },
                  ),
                const SizedBox(height: 8),
              ],
            );
          },
        ),
      ),
    ),
  );
}

class _SkinTile extends StatelessWidget {
  const _SkinTile({
    required this.skin,
    required this.selected,
    required this.onTap,
  });

  final DemoSkin skin;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = skin.config.palette;
    return ListTile(
      onTap: onTap,
      leading: _Thumb(
        // 皮肤没给色板时按设计基线浅色画（第一套就是这种情况）。
        bg: palette?.bg ?? const Color(0xFFF5F6F8),
        card: palette?.card ?? const Color(0xFFFFFFFF),
        accent: skin.accent,
      ),
      title: Text(skin.name),
      subtitle: Text(skin.note, style: theme.textTheme.bodySmall),
      trailing: selected
          ? Icon(Icons.check_circle, color: theme.colorScheme.primary)
          : null,
    );
  }
}

/// 三个小色块拼的缩略图：底 / 卡片面 / 主色点。
///
/// 不用真实截图：截图在不同 DPI 下糊，而这三个色就是客户的全部观感来源。
class _Thumb extends StatelessWidget {
  const _Thumb({required this.bg, required this.card, required this.accent});

  final Color bg;
  final Color card;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 40,
      height: 40,
      child: Stack(
        children: [
          Container(
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
            ),
          ),
          Center(
            child: Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: card,
                borderRadius: BorderRadius.circular(5),
              ),
            ),
          ),
          Positioned(
            right: 5,
            top: 5,
            child: Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
            ),
          ),
        ],
      ),
    );
  }
}
