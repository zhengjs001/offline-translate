import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../app/tokens.dart';

/// 1:1 搬运高保真原型.html 的 ICONS 字典（第 1076-1120 行）。
/// 保留原始 circle/rect/path 片段与各自 stroke-width，viewBox 0 0 24 24。
class ProtoIcon {
  ProtoIcon._();

  static const Map<String, String> inner = {
    'home': '<path d="M3 11 12 3l9 8M5 10v10h5v-6h4v6h5V10"/>',
    'noise': '<path d="M3 12c2-4 4-4 6 0s4 4 6 0"/><path d="M3 17c2-3 4-3 6 0s4 3 6 0"/>',
    'me': '<circle cx="12" cy="8" r="3.6"/><path d="M4.5 20c1.4-4 4-6 7.5-6s6.1 2 7.5 6"/>',
    'mic': '<rect x="9" y="3" width="6" height="10" rx="3"/><path d="M6 11a6 6 0 0 0 12 0M12 17v4"/>',
    'interpret': '<path d="M4 13.5a8 8 0 0 1 16 0"/><path d="M3 13.5h3v5H3z"/><path d="M18 13.5h3v5h-3z"/><path d="M16.6 9.8a3.6 3.6 0 0 1 0 4.4"/>',
    // 关于页专用 Logo（原型 L876-880）：对话框 + 双向箭头
    'aboutLogo': '<path d="M4 5h16a1.5 1.5 0 0 1 1.5 1.5v7A1.5 1.5 0 0 1 20 15H9.5L5 19v-4H4A1.5 1.5 0 0 1 2.5 13.5v-7A1.5 1.5 0 0 1 4 5z"/>'
        '<path d="M8 10h7M13 8.2 15.8 10 13 11.8"/>'
        '<path d="M16 13.5H9M11 11.7 8.2 13.5 11 15.3"/>',
    'keyboard': '<rect x="3" y="7" width="18" height="10" rx="2"/><path d="M7 11h.01M11 11h.01M15 11h.01M7 14h10"/>',
    'chat': '<path d="M21 12a8 8 0 0 1-8 8H4l2-3a8 8 0 1 1 15-5Z"/>',
    'camera': '<path d="M4 8h3l2-3h6l2 3h3v11H4Z"/><circle cx="12" cy="13" r="3.5"/>',
    'folder': '<path d="M3 7h6l2 2h10v10H3z"/>',
    'clock': '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
    'chev': '<path d="M9 5l7 7-7 7" stroke-width="1.8"/>',
    'back': '<path d="M15 5l-7 7 7 7" stroke-width="1.8"/>',
    'swap': '<path d="M4 7h15M16 4l3 3-3 3" stroke-width="1.8"/><path d="M20 17H5M8 14l-3 3 3 3" stroke-width="1.8"/>',
    'arrowR': '<path d="M5 12h14M15 6l6 6-6 6" stroke-width="1.8"/>',
    'speaker': '<path d="M4 9h3l4-3v12l-4-3H4z"/><path d="M16.5 9.5a4.5 4.5 0 0 1 0 5M19 7a8 8 0 0 1 0 10"/>',
    'check': '<path d="M4 12l5 5 11-12" stroke-width="2.2"/>',
    'x': '<path d="M6 6l12 12M18 6L6 18"/>',
    'download': '<path d="M12 3v12M7 10l5 5 5-5"/><path d="M4 21h16"/>',
    'gear': '<circle cx="12" cy="12" r="3"/><path d="M12 3v3M12 18v3M3 12h3M18 12h3M5.6 5.6l2 2M16.4 16.4l2 2M18.4 5.6l-2 2M7.6 16.4l-2 2"/>',
    'globe': '<circle cx="12" cy="12" r="9"/><path d="M3.4 12h17.2M12 3c3 3.4 3 14.6 0 18M12 3c-3 3.4-3 14.6 0 18"/>',
    'box': '<rect x="4" y="4" width="16" height="16" rx="4.5"/><path d="M8.5 15V9l3.5 3.5L15.5 9v6"/>',
    'trash': '<path d="M4 7h16M9 7V5h6v2M6.5 7l.8 13h9.4l.8-13"/><path d="M10 11v5.5M14 11v5.5"/>',
    'doc': '<path d="M6 3h8l4 4v14H6z"/><path d="M14 3v4h4"/>',
    'shield': '<path d="M12 3l7 3v6c0 5-3 7.5-7 9-4-1.5-7-4-7-9V6z"/>',
    'bluetooth': '<path d="M7 7l10 10-5 4V3l5 4L7 17"/>',
    'wave': '<path d="M2 12c2.6-6 5.4-6 8 0s5.4 6 8 0 2.6-4 4-4"/>',
    // 实心图标：fill 必须用 CURRENT_COLOR 占位符，写成 currentColor 不会被
    // [ProtoIcon.svg] 替换掉，flutter_svg 会退化成黑色（按钮里的播放三角就是
    // 这么变成黑三角的）。位置也顺手右移 1px —— 纯几何居中看起来偏左。
    'play': '<path d="M8 5l11 7-11 7z" fill="CURRENT_COLOR" stroke="none"/>',
    'pause': '<path d="M8 5v14M16 5v14" stroke-width="3"/>',
    'rain': '<path d="M7 14a5 5 0 0 1 .6-9.96A6 6 0 0 1 19 7.5 4.5 4.5 0 0 1 17.5 16"/><path d="M8 18l-1 3M12 18l-1 3M16 18l-1 3"/>',
    'wave2': '<path d="M2 14c2.5-3 5-3 7.5 0s5 3 7.5 0 4-2.4 5-1.2"/><path d="M2 19c2.5-3 5-3 7.5 0s5 3 7.5 0 4-2.4 5-1.2"/>',
    'fire': '<path d="M12 3c1 3-2 4.5-2 7a4 4 0 0 0 8 .5c0-1.8-.8-3-1.6-4.2C15.7 7 15 6 15 4.5"/><path d="M12 21a5 5 0 0 1-5-5c0-2 1-3.5 2-4.5"/>',
    'tree': '<path d="M12 3l3.5 5.5h-1.8L17 14H7l3.3-5.5H8.5z"/><path d="M12 14v6"/>',
    'cup': '<path d="M5 9h11v4.5a5 5 0 0 1-10 0z"/><path d="M16 10h1.8a2.4 2.4 0 0 1 0 4.8H16"/><path d="M8 4.5v1.8M12 4.5v1.8"/>',
    'wind': '<path d="M3 8h8.5a2.7 2.7 0 1 0-2.7-2.7"/><path d="M3 12.5h13a2.7 2.7 0 1 1-2.7 2.7"/><path d="M3 17h6a2.2 2.2 0 1 1-2 2.2"/>',
    'bolt': '<path d="M13 2 5 13h5l-1 9 8-11h-5z"/>',
    'moon': '<path d="M20 14.5A8.5 8.5 0 1 1 9.5 4 7 7 0 0 0 20 14.5z"/>',
    'bars': '<path d="M4 10v4M8 8v8M12 6v12M16 8v8M20 10v4"/>',
    'info': '<circle cx="12" cy="12" r="9"/><path d="M12 8v0M12 11v6" stroke-width="1.8"/>',
    'search': '<circle cx="10.5" cy="10.5" r="6"/><path d="M15 15l5 5"/>',
    'out': '<path d="M13 4h5v16h-5"/><path d="M3 12h10M10 8.5l3.5 3.5-3.5 3.5"/>',
    'headset': '<path d="M4 13a8 8 0 0 1 16 0"/><rect x="3" y="13" width="4" height="6" rx="2"/><rect x="17" y="13" width="4" height="6" rx="2"/>',
    'phone': '<rect x="7" y="3" width="10" height="18" rx="2.5"/><path d="M11 18.5h2"/>',
    'mail': '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M4 7l8 6 8-6"/>',
    'palette': '<circle cx="12" cy="12" r="9"/><circle cx="8.6" cy="10" r="1.3" fill="CURRENT_COLOR" stroke="none"/><circle cx="12" cy="7.6" r="1.3" fill="CURRENT_COLOR" stroke="none"/><circle cx="15.4" cy="10" r="1.3" fill="CURRENT_COLOR" stroke="none"/><path d="M12.2 20.5c-2.3 0-3.7-1.7-3.7-3.3 0-1.3.9-1.9 1.9-2.4 1.4-.7 1.4-2.3 0-3.3"/>',
  };

  /// 生成与原型一致的 SVG 字符串。
  static String svg(String name) {
    final innerPath = inner[name] ?? inner['info']!;
    return '<svg viewBox="0 0 24 24" fill="none" stroke="CURRENT_COLOR" '
        'stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round">'
        '$innerPath</svg>';
  }
}

/// 直接渲染原型图标；color 对应 currentColor，size 对应 .ic 宽高。
class ProtoIconWidget extends StatelessWidget {
  final String name;
  final double size;
  final Color? color;

  const ProtoIconWidget(this.name, {super.key, this.size = 20, this.color});

  @override
  Widget build(BuildContext context) {
    // 兜底不能是纯黑：深色壳里没继承到 IconTheme 时，图标会直接消失在深底上。
    final effectiveColor = color ?? IconTheme.of(context).color ?? Tokens.of(context).t2;
    final hex = '#${effectiveColor.toARGB32().toRadixString(16).padLeft(8, '0').substring(2)}';
    // 父级紧约束（Container 44x44 之类）会无视 SvgPicture 自带宽高，把图标拉满整格。
    // UnconstrainedBox 让子节点按 size 落位，自身占满父约束并居中。
    return UnconstrainedBox(
      constrainedAxis: null,
      child: SizedBox(
        width: size,
        height: size,
        child: SvgPicture.string(ProtoIcon.svg(name).replaceAll('CURRENT_COLOR', hex)),
      ),
    );
  }
}
