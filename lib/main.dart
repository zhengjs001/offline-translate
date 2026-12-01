import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app/app.dart';
import 'core/app_state.dart';
import 'core/device_tier.dart';
import 'core/prefs.dart';
import 'engine/model_downloader.dart';
import 'engine/package_index.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final state = AppState();

  // 二期 W8：恢复上次退出时的界面偏好与翻译历史（失败不阻塞启动）。
  try {
    await state.bindStore(await SharedPrefsStore.open());
  } catch (_) {
    // 平台通道不可用等异常：按全新安装处理。
  }

  // 二期 W8：装配真实下载引擎（失败则退回一期模拟进度，不阻塞启动）。
  try {
    final support = await getApplicationSupportDirectory();
    final modelsDir = Directory('${support.path}/models');
    final downloader = ModelDownloader(rootDir: modelsDir);

    // 解析内置 index，为已配置源的包建任务（当前仓库为 PENDING 占位则跳过）。
    const resolver = RepositoryResolver();
    final snapshot = await PackageIndexRepository().load(resolver: resolver);
    if (snapshot.hasConfiguredSource) {
      for (final spec in snapshot.packages) {
        final task = buildTask(spec, resolver);
        if (task != null) downloader.upsert(task);
      }
    }

    // UI 的 asr / tts 映射到 index 中的包 id。
    final idMap = <String, String>{};
    for (final spec in snapshot.packages) {
      if (spec.kind == 'asr') idMap['asr'] = spec.id;
      if (spec.kind == 'tts') idMap['tts'] = spec.id;
    }
    await state.attachDownloader(downloader, idMap: idMap);

    // 二期 W8：机型档位过滤——按 index 里的 minDeviceRamMb 判断哪些包跑得动。
    // 探测失败（拿不到内存）就不注入，AppState 会一律放行。
    final ramMb = await DeviceProbe.totalRamMb();
    if (ramMb != null) {
      state.configureDeviceLimits(
        ramMb: ramMb,
        minRamByUiId: {
          for (final spec in snapshot.packages)
            if (spec.kind == 'asr' || spec.kind == 'tts') spec.kind: spec.minDeviceRamMb,
        },
      );
    }
  } catch (_) {
    // 目录不可用等异常：保持一期模拟进度，保证 App 可用。
  }

  runApp(OfflineTranslateApp(state: state));
}
