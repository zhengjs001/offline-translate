import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/system_channel_stub.dart';

/// 全包测试的默认原生通道桩（见 `support/system_channel_stub.dart`）。
///
/// 资源页进页面就会探「哪些语种已下载」，走的是 `kunjingai/system.hasGms`。
/// 不给默认应答的话，未注册通道永不回包 → 引擎的 `.timeout(2s)` 留下悬挂
/// Timer → adapt_test / golden_test / widget_test 全部在收尾断言上挂掉。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  // SDK 的文案现在**跟随宿主 locale**（客户 App 是英文，SDK 里就该是英文）。
  // 测试里没显式给 `MaterialApp.locale` 的地方会取「系统语言」——不钉住的话
  // 结果取决于跑测机器的区域设置（CI 是 en_US），同一份代码两台机器红绿不同。
  // 本项目面向中文市场，默认钉中文；要验证英文 / 表外语言见 `l10n_test.dart`。
  TestWidgetsFlutterBinding.instance.platformDispatcher.localesTestValue =
      const [Locale('zh')];
  // 上面这行会让 binding 装一个「所有 HTTP 一律返回 400」的假 HttpOverrides，
  // 连累纯 dart:test 的 downloader_test（它靠本机 HttpServer 跑真实下载）。
  // 本文件只是为了给通道打桩，不需要拦截网络，照样恢复成真实现。
  HttpOverrides.global = null;
  installSystemChannelStub();
  installBgChannelStub();
  // path_provider 也走通道。不桩的话 ASR 预热永远停在 loading，
  // 听译页的加载环会一直转，pumpAndSettle 全部超时（见 support 里的注释）。
  installPathProviderStub();
  await testMain();
}
