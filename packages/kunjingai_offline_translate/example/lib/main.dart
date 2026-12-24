import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart' show SlidePageRoute;
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

import 'demo_panel.dart';
import 'skin_sheet.dart';
import 'skins.dart';

/// 客户视角的集成 demo —— 整个文件就是客户需要写的东西。
///
/// 刻意做到三件事都不用客户操心：
///   1. 不用配 Android 权限 / 前台服务（AAR 自带清单）
///   2. 不用配路由表（SDK 自带页面表，跳转直接构造页面）
///   3. 不用管状态作用域（`wrap` 一行包住即可，漏了也不崩）
///
/// 另外两个 AppBar 图标（palette / tune）是**demo 附加件**，客户 App 不需要：
/// 一个换客户外观样本，一个调品牌参数 + 导出自检 JSON。
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 装配：状态 / 本地存储 / 下载引擎 / 资源索引 / 合包迁移 / 机型档位
  await KunjingAiTranslateKit.initialize();

  // 客户自定义外观的写法就是这几行（本 demo 用「切皮肤」代替，见 skins.dart）：
  //   KunjingAiTranslateKit.configure(
  //     brand: const KunjingAiBrand(accent: Color(0xFF2F6BE4)),
  //     grid: const KunjingAiGrid(columns: 3, tileHeight: 96),
  //   );
  useSkin(demoSkins.first);

  // wrap 提供状态作用域：套了它，下载进度 / 连接状态才会自动重画
  runApp(KunjingAiTranslateKit.wrap(child: const DemoApp()));
}

class DemoApp extends StatelessWidget {
  const DemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    // 订阅皮肤：**宿主壳自己**也要跟着客户走。只换 SDK 不换壳会看到
    // 「SDK 是纯黑的、它的容器还是白的」，那不是客户 App 的样子。
    return ValueListenableBuilder<DemoSkin>(
      valueListenable: currentSkin,
      builder: (context, skin, _) {
        // 页面底必须显式写进宿主 Theme：SDK 页面是普通 Scaffold，底色走
        // `Theme.of(context).scaffoldBackgroundColor`。只给 colorSchemeSeed 时
        // Material 3 会按种子色给 surface 上色 —— awei 的黄种子把 #F4F5F7
        // 染成了奶油黄 #FDF9ED，和客户稿的浅灰对不上。深色皮肤同理兜底。
        final palBg = skin.config.palette?.bg;
        final lightBg = palBg ?? const Color(0xFFF5F6F8); // 设计基线 lightBg
        final darkBg = palBg ?? const Color(0xFF0B0C0E); // 设计基线 darkBg
        return MaterialApp(
          title: '离线翻译 SDK Demo',
          debugShowCheckedModeBanner: false,
          // 深浅色与主色一起给：SDK 的色板基线（Palette.light / dark）是按
          // 宿主 Theme 的 brightness 选的，只改 SDK 的 palette 不改这里，
          // 没被覆盖到的字段会从浅色基线取，深色壳里会突然冒出浅灰。
          themeMode: skin.dark ? ThemeMode.dark : ThemeMode.light,
          theme: ThemeData(
            colorSchemeSeed: skin.accent,
            brightness: Brightness.light,
            scaffoldBackgroundColor: lightBg,
          ),
          darkTheme: ThemeData(
            colorSchemeSeed: skin.accent,
            brightness: Brightness.dark,
            scaffoldBackgroundColor: darkBg,
          ),
          // 界面文案要三个都给：只给 locale 会被解析回英文（默认
          // supportedLocales 只有 en_US），Material 自带控件也会是英文。
          // 客户想跟随系统就把 locale 这一行删掉。
          locale: const Locale('zh'),
          supportedLocales: KunjingAiTranslateKit.supportedLocales,
          localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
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
                  // demo 附加件 ①：换客户外观（默认 / VUB / 追豆 / awei / 拍问）
                  IconButton(
                    tooltip: '换客户外观',
                    onPressed: () => showSkinSheet(context),
                    icon: const Icon(Icons.palette_outlined),
                  ),
                  // demo 附加件 ②：调品牌参数 / 字号 / 宫格，看自检 JSON
                  IconButton(
                    tooltip: '品牌调节 · 自检',
                    onPressed: () => Navigator.of(context).push(
                      SlidePageRoute<void>(page: const DemoPanelPage()),
                    ),
                    icon: const Icon(Icons.tune),
                  ),
                ],
              ),
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const Text('下面这个六宫格就是 SDK 提供的入口组件：'),
                  const SizedBox(height: 6),
                  Text(
                    '当前外观：${currentSkin.value.name}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const KunjingAiEntryGrid(),
                  const SizedBox(height: 24),
                  const Text(
                    '点任意一格会直接进入 SDK 的页面；\n'
                    'Android 权限、前台服务、通道、资源、路由全部由 SDK 自带。\n\n'
                    '右上角 palette 换客户外观（默认 / VUB / 追豆 / awei / 拍问），'
                    'tune 调品牌与自检 —— 两个都是 demo 附加件，客户 App 不需要它。',
                    style: TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
