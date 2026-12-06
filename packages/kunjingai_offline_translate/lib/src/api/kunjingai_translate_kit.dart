import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../core/app_state.dart';
import '../core/device_tier.dart';
import '../core/prefs.dart';
import '../engine/legacy_migration.dart';
import '../engine/model_downloader.dart';
import '../engine/package_index.dart';
import 'kunjingai_config.dart';
import 'kunjingai_theme.dart';

/// SDK 门面。
///
/// 客户 App 里就是这几行：
///
/// ```dart
/// Future<void> main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///
///   // 1) 装配：状态 + 本地存储 + 下载引擎 + 资源索引（不联网也能起来）
///   await KunjingAiTranslateKit.initialize();
///
///   // 2) 可选：换品牌主色 / 六宫格参数
///   KunjingAiTranslateKit.configure(
///     brand: KunjingAiBrand(accent: const Color(0xFF2F6BE4)),
///     grid: const KunjingAiGrid(columns: 3, tileHeight: 88),
///   );
///
///   runApp(KunjingAiTranslateKit.wrap(child: MyApp()));
/// }
///
/// // 3) 任意页面放六宫格入口
/// const KunjingAiEntryGrid(),
/// ```
///
/// `configure()` 改完当场生效，不需要 setState —— 六页与六宫格都订阅了
/// [KunjingAiTheme.config]。
class KunjingAiTranslateKit {
  const KunjingAiTranslateKit._();

  /// SDK 版本号。客户上报问题时附上它，我们据此定位是哪一版。
  ///
  /// 与 `pubspec.yaml` 的 version 手工同步：SDK 不引入 build_runner，
  /// 一行常量换掉（`test/sdk_version_test.dart` 会断言两者一致）。
  static const String version = '0.1.0';

  static AppState? _state;
  static Future<void>? _initializing;

  /// 装配好的状态。没调 `initialize()` 就读会抛 —— 早抛比让页面崩在半路好。
  static AppState get state {
    final s = _state;
    if (s == null) {
      throw StateError('还没装配：请先 `await KunjingAiTranslateKit.initialize()`。');
    }
    return s;
  }

  /// 是否已装配完成。
  static bool get isInitialized => _state != null;

  /// 装配 SDK：建状态、接本地存储、挂下载引擎、解析资源索引。
  ///
  /// 幂等：重复调用直接返回同一个 Future，不会建出两套下载器（两套会各自写
  /// `_tasks.json`，进度互相覆盖）。
  ///
  /// **不联网也必须能起来**：目录不可用、索引解析失败、没有网络，全部降级成
  /// 「资源页显示未下载」，绝不抛给调用方 —— 翻译 App 起不来比少个下载严重。
  ///
  /// [modelsDirOverride] 只给测试用（默认 `<support>/models`）。
  static Future<void> initialize({Directory? modelsDirOverride}) {
    return _initializing ??= _doInitialize(modelsDirOverride);
  }

  static Future<void> _doInitialize(Directory? modelsDirOverride) async {
    final state = AppState();
    _state = state;
    KunjingAiRuntime.state = state;

    // 恢复上次退出时的界面偏好与翻译历史（失败不阻塞启动）。
    try {
      await state.bindStore(await SharedPrefsStore.open());
    } catch (_) {
      // 平台通道不可用等异常：按全新安装处理。
    }

    try {
      final modelsDir = modelsDirOverride ??
          Directory('${(await getApplicationSupportDirectory()).path}/models');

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

      // 解析内置 index，为已配置源的包建任务（仓库为 PENDING 占位则跳过）。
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
      // 不核对就会出现「资源页说已下载 / 听译页说请先下载」的自相矛盾。
      // 不 await：只 stat 不比 SHA，但仍要走一轮 IO + 一次 manifest 请求，
      // 不该挡住首屏；核对完会 notifyListeners 让两张页面一起更新。
      unawaited(state.reconcilePackages());

      // 机型档位过滤——按（已选定的）包定义的 minDeviceRamMb 判断跑不跑得动。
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
      // 目录不可用等异常：保持「资源未下载」的初始态，保证 App 可用。
    }
  }

  /// 取某个 index 包 id 的内存门槛（已选定变体；找不到按 0 = 不限制）。
  static int _minRamOf(List<PackageSpec> specs, String id) {
    for (final s in specs) {
      if (s.id == id) return s.minDeviceRamMb;
    }
    return 0;
  }

  /// 把客户 App 包上状态作用域。
  ///
  /// 套了它，页面才会在状态变化时自动重画；不套也能跑（[AppScope.of] 会回落到
  /// 全局运行时），但下载进度、连接状态这些要靠宿主自己 rebuild 才会动。
  /// 所以文档里一律要求套 —— 一行代码换掉一整类「界面不刷新」的问题。
  static Widget wrap({required Widget child}) {
    return AppScope(state: state, child: child);
  }

  /// 更新品牌 / 宫格配置，当场生效。
  ///
  /// 只传想改的那一项即可，未传的沿用上一次的值：
  /// ```dart
  /// KunjingAiTranslateKit.configure(brand: KunjingAiBrand(accent: Colors.teal));
  /// ```
  static void configure({KunjingAiBrand? brand, KunjingAiGrid? grid}) {
    KunjingAiTheme.apply(
      KunjingAiTheme.config.value.copyWith(brand: brand, grid: grid),
    );
  }

  /// 恢复默认外观（去掉客户品牌色）。
  static void resetAppearance() {
    KunjingAiTheme.apply(const KunjingAiConfig());
  }

  /// 释放 SDK（宿主 App 退出 / 测试 tearDown 用）。
  ///
  /// 不调也不会崩，但下载器与前台服务通知会一直挂着。测试里必须调，
  /// 否则全局 state 会串到下一个用例。
  static void dispose() {
    _state?.dispose();
    _state = null;
    _initializing = null;
    KunjingAiRuntime.reset();
  }
}
