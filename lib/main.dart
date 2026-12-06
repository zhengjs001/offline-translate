import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app/app.dart';
import 'core/app_state.dart';
import 'core/device_tier.dart';
import 'core/prefs.dart';
import 'engine/legacy_migration.dart';
import 'engine/model_downloader.dart';
import 'engine/package_index.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final state = AppState();

  // 二期 W10：接真实蓝牙状态。不 await —— 蓝牙没授权 / 没有蓝牙都不该拖慢
  // 首帧，状态到了 AppState 会自己通知 UI 重画。
  unawaited(state.bt.start());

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
    // 合包迁移（tts.kokoro-zh + tts.supertonic-3 → tts.all）必须在 downloader
    // 构造 / restore 之前跑完：`_tasks.json` 里那两个老 id 一旦被 restore，
    // 资源页就会多出两个永远停在 0% 的僵尸条目。
    await LegacyMigration.run(modelsDir);
    // 顺手回收 ASR 包里那份永不加载的 fixed encoder（约 191 MB）。只删不掉
    // 数据：动态长度版在就删固定版，不在就原样留着。
    LegacyMigration.reclaimAsrEncoder(modelsDir).ignore();
    // 通知走 AppState 的统一出口：大包和语种下载共用一条通知，谁在跑显示谁。
    final downloader = ModelDownloader(
      rootDir: modelsDir,
      noticeSink: state.pkgNoticeSink,
    );

    // 机型内存要在选包之前拿到：同一个包 id 有多个档位变体（int8 / int8g），
    // 必须先按内存选定一条再 upsert，否则后写的低配变体会覆盖高配变体。
    final ramMb = await DeviceProbe.totalRamMb();

    // 解析内置 index，为已配置源的包建任务（当前仓库为 PENDING 占位则跳过）。
    const resolver = RepositoryResolver();
    final snapshot = await PackageIndexRepository().load(resolver: resolver);
    final specs = resolveVariants(snapshot.packages, ramMb: ramMb);

    if (snapshot.hasConfiguredSource) {
      for (final spec in specs) {
        final task = buildTask(spec, resolver);
        if (task != null) downloader.upsert(task);
      }
    }

    // UI id → index 包 id。规则见 `buildUiIdMap`（TTS 多包时不能再覆盖写）。
    final idMap = buildUiIdMap(specs);
    await state.attachDownloader(downloader, idMap: idMap);

    // 冷启动对账：`done` 只是标记，文件可能已不在或被服务端换包换掉。
    // 不核对就会出现「资源页说已下载 917 MB / 听译页说请先下载」的自相矛盾。
    // 不 await：只 stat 不比 SHA，但仍要走一轮 IO + 一次 manifest 请求，
    // 不该挡住首屏；核对完会 notifyListeners 让两张页面一起更新。
    unawaited(state.reconcilePackages());

    // 二期 W8：机型档位过滤——按（已选定的）包定义的 minDeviceRamMb 判断跑不跑得动。
    // 探测失败（拿不到内存）就不注入，AppState 会一律放行。
    if (ramMb != null) {
      state.configureDeviceLimits(
        ramMb: ramMb,
        minRamByUiId: {
          for (final e in idMap.entries) e.key: _minRamOf(specs, e.value),
        },
      );
    }
  } catch (_) {
    // 目录不可用等异常：保持一期模拟进度，保证 App 可用。
  }

  runApp(OfflineTranslateApp(state: state));
}

/// 取某个 index 包 id 的内存门槛（已选定变体；找不到按 0 = 不限制）。
int _minRamOf(List<PackageSpec> specs, String id) {
  for (final s in specs) {
    if (s.id == id) return s.minDeviceRamMb;
  }
  return 0;
}
