import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kunjingai_offline_translate/host.dart' show SlidePageRoute;
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

import 'skins.dart';

/// Demo 附加件：**品牌调节面板 + 自检页**。
///
/// 这个文件**不是集成必需的**。客户接入照 `main.dart` 那三步就够了；
/// 这里的东西是给我们和客户看「外观能调到什么程度」「出问题时数据长什么样」。
///
/// 放两件事：
///   1. 实时调 `KunjingAiBrand` / `KunjingAiGrid` 的每一项，六宫格当场变形 ——
///      客户提「主色换成我们的蓝、字再大一点」时，不用改代码就能给结论；
///   2. 一键调 `KunjingAiTranslateKit.diagnostics()` 并把 JSON 复制走 ——
///      报障时客户截这一屏，能一次回答 80% 的问题。
///
/// 调参是**叠在当前皮肤之上**的：进来时的初值就是那套客户的原始参数，
/// 面板里的「恢复默认」回到该皮肤，不是回到 SDK 基线（见 [_reset]）。
class DemoPanelPage extends StatefulWidget {
  const DemoPanelPage({super.key});

  @override
  State<DemoPanelPage> createState() => _DemoPanelPageState();
}

class _DemoPanelPageState extends State<DemoPanelPage> {
  /// 客户品牌色候选。null = SDK 默认色（译了么蓝）。
  static const _accents = <(String, Color?)>[
    ('SDK 默认', null),
    ('VUB 蓝', Color(0xFF0A84FF)),
    ('追豆钢蓝', Color(0xFF68A6C5)),
    ('awei 黄', Color(0xFFFEF02F)),
    ('拍问薄荷绿', Color(0xFF66D4AF)),
    ('青绿', Color(0xFF2AA88F)),
    ('橙', Color(0xFFE8833A)),
    ('红', Color(0xFFE5484D)),
    ('紫', Color(0xFF7C5CE0)),
  ];

  Color? _accent;
  double _fontScale = 1.0;
  int _columns = 2;
  double _tileHeight = 99.5;
  double _gap = 14;
  double _radius = 22;

  /// 进来时那套皮肤的原始参数 —— 「恢复默认」回这里。
  late final DemoSkin _skin;

  @override
  void initState() {
    super.initState();
    _skin = currentSkin.value;
    _accent = _skin.config.brand.accent;
    _fontScale = _skin.config.brand.fontScale;
    _columns = _skin.config.grid.columns;
    _tileHeight = _skin.config.grid.tileHeight;
    _gap = _skin.config.grid.gap;
    _radius = _skin.config.grid.radius;
  }

  /// 每次拖动都真的写进 SDK 的全局配置 —— 面板里看到的与实际页面一致，
  /// 不是另画一个预览（那样迟早出现「面板里好看、真页面不这样」）。
  ///
  /// **基于当前皮肤改**，不能凭空造一份 `KunjingAiConfig`：`copyWith` 的
  /// null 语义是「沿用上一次」，直接 `configure(brand: ...)` 会把 VUB 的蓝
  /// 抹回基线绿、把深色板留在原地配一个浅色主色。
  void _apply() {
    final base = _skin.config;
    KunjingAiTheme.apply(
      base.copyWith(
        brand: KunjingAiBrand(
          accent: _accent,
          fontScale: _fontScale,
          brightness: base.brand.brightness,
        ),
        grid: KunjingAiGrid(
          columns: _columns,
          tileHeight: _tileHeight,
          gap: _gap,
          radius: _radius,
        ),
      ),
    );
    setState(() {});
  }

  /// 回到**这套皮肤**的原始参数（不是回到 SDK 基线）。
  ///
  /// 用 `useSkin` 全量替换，而不是 `resetAppearance()`：后者会连色板一起清掉，
  /// 深色壳里只剩一个「白底 + 深色文字」的混搭界面。
  void _reset() {
    useSkin(_skin);
    setState(() {
      _accent = _skin.config.brand.accent;
      _fontScale = _skin.config.brand.fontScale;
      _columns = _skin.config.grid.columns;
      _tileHeight = _skin.config.grid.tileHeight;
      _gap = _skin.config.grid.gap;
      _radius = _skin.config.grid.radius;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('品牌调节 · 自检'),
        actions: [
          IconButton(
            tooltip: '恢复默认',
            onPressed: _reset,
            icon: const Icon(Icons.restart_alt),
          ),
          IconButton(
            tooltip: '自检 JSON',
            onPressed: () => Navigator.of(context).push(
              SlidePageRoute<void>(page: const DiagnosticsPage()),
            ),
            icon: const Icon(Icons.fact_check_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Text(
              '这里改的每一项都会立刻写进 SDK 的全局配置，下面预览与真实页面同步。\n'
              '初值取自当前外观「${_skin.name}」，右上角 ↺ 就是回到它。\n'
              '客户 App 里不需要这个页面，它的用途是谈外观、和排障。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.5),
            ),
          ),
          _label('主色（只影响按钮 / 选中态 / 进度条，背景与正文不动）'),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final (name, color) in _accents)
                _Swatch(
                  name: name,
                  color: color,
                  selected: _accent == color,
                  onTap: () {
                    _accent = color;
                    _apply();
                  },
                ),
            ],
          ),
          const SizedBox(height: 20),
          _slider('字号刻度 fontScale', _fontScale, 0.8, 1.5, 7,
              (v) => v.toStringAsFixed(2), (v) { _fontScale = v; _apply(); }),
          _slider('每行列数 columns', _columns.toDouble(), 2, 4, 2,
              (v) => v.toInt().toString(), (v) { _columns = v.toInt(); _apply(); }),
          _slider('单卡高度 tileHeight', _tileHeight, 64, 180, 58,
              (v) => v.toStringAsFixed(0), (v) { _tileHeight = v; _apply(); }),
          _slider('间距 gap', _gap, 0, 32, 32,
              (v) => v.toStringAsFixed(0), (v) { _gap = v; _apply(); }),
          _slider('圆角 radius', _radius, 0, 24, 24,
              (v) => v.toStringAsFixed(0), (v) { _radius = v; _apply(); }),
          const SizedBox(height: 8),
          _label('预览（点格子只提示，不跳转）'),
          KunjingAiEntryGrid(
            onTap: (ctx, route, index) {
              ScaffoldMessenger.of(ctx).showSnackBar(
                SnackBar(
                  content: Text('第 ${index + 1} 格 → $route'),
                  duration: const Duration(milliseconds: 900),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(text, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
      );

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    int divisions,
    String Function(double) fmt,
    ValueChanged<double> onChanged,
  ) {
    return Row(
      children: [
        SizedBox(width: 132, child: Text(label, style: const TextStyle(fontSize: 12))),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            label: fmt(value),
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 44,
          child: Text(fmt(value), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12)),
        ),
      ],
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch({
    required this.name,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String name;
  final Color? color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = color ?? const Color(0xFF2AA88F);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: c.withValues(alpha: selected ? 0.16 : 0.06),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected
                ? c
                : Theme.of(context).colorScheme.outlineVariant,
            width: selected ? 2 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 14, height: 14, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
            const SizedBox(width: 6),
            Text(name, style: const TextStyle(fontSize: 12)),
          ],
        ),
      ),
    );
  }
}

/// 自检页：把 `diagnostics()` 的 JSON 原样摊出来，可一键复制。
///
/// 不做「美化成人话」的二次加工 —— 客服要的是能原封不动发给我们的东西，
/// 二次加工会丢字段，反而要多问一轮。
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  String _json = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final text = await KunjingAiTranslateKit.diagnostics();
      if (mounted) setState(() => _json = text);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('自检'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: () {
              setState(() => _json = '');
              _load();
            },
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: '复制',
            onPressed: _json.isEmpty
                ? null
                : () async {
                    await Clipboard.setData(ClipboardData(text: _json));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制，直接发给对接人')),
                    );
                  },
            icon: const Icon(Icons.copy_all),
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          _error != null ? '自检失败：$_error' : (_json.isEmpty ? '读取中…' : _json),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.45),
        ),
      ),
    );
  }
}
