import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

import 'demo_panel.dart';

/// 客户视角的集成 demo —— 整个文件就是客户需要写的东西。
///
/// 刻意做到三件事都不用客户操心：
///   1. 不用配 Android 权限 / 前台服务（AAR 自带清单）
///   2. 不用配路由表（SDK 自带页面表，跳转直接构造页面）
///   3. 不用管状态作用域（`wrap` 一行包住即可，漏了也不崩）
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 装配：状态 / 本地存储 / 下载引擎 / 资源索引 / 合包迁移 / 机型档位
  await KunjingAiTranslateKit.initialize();

  // 换成客户自己的品牌色与宫格节奏（不传就是 SDK 默认）
  KunjingAiTranslateKit.configure(
    brand: const KunjingAiBrand(accent: Color(0xFF2F6BE4)),
    grid: const KunjingAiGrid(columns: 3, tileHeight: 96, gap: 12, radius: 16),
  );

  // wrap 提供状态作用域：套了它，下载进度 / 连接状态才会自动重画
  runApp(KunjingAiTranslateKit.wrap(child: const DemoApp()));
}

class DemoApp extends StatelessWidget {
  const DemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '离线翻译 SDK Demo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: const Color(0xFF2F6BE4)),
      // 这里是 demo 里唯一一个**容易踩**的地方，客户自己写入口时也会踩：
      // 用外层 build 的 `context` 调 Navigator.of 是找不到 Navigator 的 ——
      // 那个 context 在 MaterialApp **之上**，点了按钮只会抛
      // 「Navigator operation requested with a context that does not include a Navigator」，
      // release 包看不出来，表现就是「点了没反应」。
      // 所以下面套一个 Builder，拿 MaterialApp 之下的 context。
      home: Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(
            title: const Text('客户 App（空壳集成）'),
            actions: [
              // demo 附加件，不是集成必需：调品牌色 / 字号 / 宫格，看自检 JSON
              IconButton(
                tooltip: '品牌调节 · 自检',
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const DemoPanelPage()),
                ),
                icon: const Icon(Icons.tune),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: const [
              Text('下面这个六宫格就是 SDK 提供的入口组件：'),
              SizedBox(height: 12),
              KunjingAiEntryGrid(),
              SizedBox(height: 24),
              Text(
                '点任意一格会直接进入 SDK 的页面；\n'
                'Android 权限、前台服务、通道、资源、路由全部由 SDK 自带。\n\n'
                '右上角 tune 是 demo 附加件（品牌调节 / 自检），客户 App 不需要它。',
                style: TextStyle(fontSize: 12, color: Colors.black54),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
