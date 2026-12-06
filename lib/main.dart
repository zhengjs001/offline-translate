import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/host.dart';

import 'app/app.dart';

/// 宿主入口。
///
/// 装配全部收进 `KunjingAiTranslateKit.initialize()`（状态 / 本地存储 / 下载引擎 /
/// 资源索引 / 合包迁移 / 机型档位），这里只负责「装好 → 起 App」。
///
/// 这么写的意义不只是行数：客户拿到 SDK 后 `main()` 的第一步和我们**完全一样**，
/// 所以我们每次启动都在替客户验证那条装配路径。宿主再单独写一份装配，等于让
/// 客户走一条我们从不执行的路。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await KunjingAiTranslateKit.initialize();

  runApp(OfflineTranslateApp(state: KunjingAiTranslateKit.state));
}
