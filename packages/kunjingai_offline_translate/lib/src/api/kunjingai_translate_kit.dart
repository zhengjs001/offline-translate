import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';

import '../core/app_state.dart';
import '../core/device_port.dart';
import '../core/device_tier.dart';
import '../core/diag.dart';
import '../core/l10n/app_strings.dart';
import '../core/prefs.dart';
import '../diag/asr_probe.dart';
import '../engine/legacy_migration.dart';
import '../engine/model_downloader.dart';
import '../engine/native_bg_transfer.dart';
import '../engine/package_index.dart';
import '../engine/tts/system_tts.dart';
import 'kunjingai_config.dart';
import 'kunjingai_platform.dart';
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
  static const String version = '0.1.10';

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

  /// 当前平台是否在支持范围内。**Android 与 iOS 都算支持**（[KunjingAiPlatform]）。
  ///
  /// 宿主可以据此决定首页要不要露出入口：不支持的平台（web / 桌面）返回 `false`，
  /// 别把 `KunjingAiEntryGrid` 摆出来就行（摆出来也会被置灰）。
  static bool get isPlatformSupported => KunjingAiPlatform.isSupported;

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

    // 宿主可能在 initialize() 之前就注入了外设端口，这里补挂。
    if (_pendingDevice != null) {
      state.attachDevice(_pendingDevice);
      _pendingDevice = null;
    }

    // 恢复上次退出时的界面偏好与翻译历史（失败不阻塞启动）。
    try {
      await state.bindStore(await SharedPrefsStore.open());
    } catch (_) {
      // 平台通道不可用等异常：按全新安装处理。
    }

    // 不支持的平台（web / 桌面）上**不做原生装配** —— `kunjingai/system` 等
    // 通道在这些平台上不存在，继续走下去只会连环 `MissingPluginException`。
    // 停在这里的含义是「状态可用、资源全未就绪」：页面能打开，跳转会被
    // `KunjingAiPlatform` 门控挡住并提示。
    if (!KunjingAiPlatform.isSupported) return;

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
      //
      // iOS 额外挂上传输层：450 MB 的包靠 `beginBackgroundTask` 只买到几十秒，
      // 真「后台下完」必须把传输交给系统的 background URLSession（见 BgSession）。
      // 其它平台传 null，保持原来的 HttpClient + Range 续传。
      final bgTransfer =
          NativeBgTransfer.available ? NativeBgTransfer() : null;
      bgTransfer?.install();

      /// **不再注入前台判定**（A+ 之后它是个坑）。
      ///
      /// 原来这里按 `lifecycleState` 决定「这一轮文件走 HttpClient 还是原生
      /// 会话」，本意是躲开系统对 background session 的吞吐节流。真机 16 分钟
      /// 重测证明代价完全不对等：前台发起的所有文件都走了 HttpClient，用户一
      /// 锁屏、Dart isolate 一冻，传输就地停摆，`BgSession` 一次都没被用上 ——
      /// 表现就是「锁屏后进度永远停在切走那一刻」。
      ///
      /// 现在只要注入了 [NativeBgTransfer] 就一律走系统后台会话（批量预投递），
      /// 速度换「锁屏也能下完」，这是用户明确要的取舍。
      final downloader = ModelDownloader(
        rootDir: modelsDir,
        noticeSink: state.pkgNoticeSink,
        bgTransfer: bgTransfer,
        // 用户 2026-12-14 明确要求：系统失败（断网/校验/僵死等）绝不停在
        // 「暂停」等人点继续，退避后无限自动重试直到下完。用户主动暂停
        // 仍是唯一例外（pausedByUser，引擎内部已隔离）。
        autoRetryIndefinitely: true,
      );

      // iOS 发音人清单：**启动就探一次**，别等用户点喇叭。
      //
      // 缓存是同步读的（`canSpeakLang` 在 build 期调用，不能 await）：听译页
      // 的「仅文字」角标、喇叭是否置灰都看它。不预热的话首屏会把 `th` / `ms`
      // 标成仅文字，用户连点的机会都没有；反过来，点下去才探又会弹一句
      // 「该语种暂不支持语音播报」。一次通道往返 <1 ms，代价可以忽略。
      //
      // 安卓 / 桌面 `platformSupported` 为 false，这里直接跳过。
      if (SystemTts.platformSupported) {
        unawaited(SystemTts.ensureProbed());
      }

      // 机型内存要在选包之前拿到：同一个包 id 有多个档位变体（int4 / int8g / int8），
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

      // 调试口：App 容器的 `Documents/auto_probe` 存在时，启动就自动跑一次 ASR 实测。
      // 没有这个文件时只多一次 `exists()`，正式包里留着也无害。
      //
      // 为什么要它：iOS 这边没有调试器、也点不了屏幕（Windows 无 Xcode），
      // 内存这类要反复量的指标，总不能让用户每次点五步。详见 [AutoAsrProbe]。
      //
      // **不 await**：它会加载 900 MB 模型、跑 6 秒，绝不能挡住首屏。
      unawaited(AutoAsrProbe.maybeRun());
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
  ///
  /// **必须放在宿主 `MaterialApp` 里面**（`home:` 或 `builder:`）：里面的
  /// `_LocaleSync` 要读宿主 locale 才能跟着切语言。放到 `runApp` 顶层不会报错，
  /// 只是读不到 locale、联动静默失效。
  static Widget wrap({required Widget child}) {
    // 允许回落到全局运行时（与 [diagnostics] 同口径）：测试可以只塞一份
    // `KunjingAiRuntime.state` 就验集成，不必为了包一层去跑整条原生装配。
    final s = _state ?? KunjingAiRuntime.state;
    if (s == null) {
      throw StateError('还没装配：请先 `await KunjingAiTranslateKit.initialize()`。');
    }
    return AppScope(
      state: s,
      child: _LifecycleSync(state: s, child: _LocaleSync(child: child)),
    );
  }

  /// SDK 支持的界面语言（14 种），直接填进宿主 `MaterialApp.supportedLocales`。
  ///
  /// 顺序是 `[en, ...]`：宿主 locale 不在表里时 Flutter 回落**第一个**（英文）。
  /// 含 `zh-Hant`（脚本码 `Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')`），
  /// 其余 13 种见 `AppStrings.supportedLocales`。
  static const List<Locale> supportedLocales = AppStrings.supportedLocales;

  /// 本地化代理，填进宿主 `MaterialApp.localizationsDelegates`。
  ///
  /// 四个都要：只给自己的 [AppStringsDelegate] 的话，SDK 文案是中文了，但
  /// Material 自带控件（日期选择器、系统级弹窗按钮）还是英文 —— 客户一眼就能
  /// 看出「这里面混了两种语言的组件」。
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates = [
    AppStringsDelegate(),
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ];

  /// 自检：把「这台机器上 SDK 到底什么状态」吐成一段 JSON。
  ///
  /// 客服让客户截图这一屏，能一次回答 80% 的报障：
  ///   * 跑的是什么平台 → `platform` / `platformSupported`（iOS 上是否支持）
  ///   * 够不够内存跑 ASR → `deviceRamMb`
  ///   * 哪个包没下 / 下到一半 → `packages`
  ///   * 有没有 GMS → `gms`（false 说明文字与拍照翻译用不了）
  ///   * 资源占了多大 → `cacheSize`
  ///
  /// **刻意不含授权信息**：本期不做许可证（见方案 §5），别让客户以为有证书。
  ///
  /// 全部字段都是「读现状」，不会触发下载、不会改状态 —— 客服可以让客户反复点。
  static Future<String> diagnostics() async {
    // 与 `state` getter 的区别：这里允许回落到全局运行时。
    // 生产路径上两者恒等（`initialize` 先写 `_state` 再写 runtime）；
    // 测试里可以只塞 runtime 就验诊断，不必为了拿一段 JSON 去跑整条装配。
    final s = _state ?? KunjingAiRuntime.state;
    if (s == null) {
      throw StateError('还没装配：请先 `await KunjingAiTranslateKit.initialize()`。');
    }
    final packages = <String, Map<String, Object?>>{};
    for (final id in s.pkgIds) {
      final pct = s.progress(id);
      packages[id] = {
        'status': s.status(id).name,
        // 进度保留两位小数：客户截图里 0.3333333 那种数字没有意义
        'progress': double.parse(pct.toStringAsFixed(2)),
      };
    }

    final data = <String, Object?>{
      'sdkVersion': version,
      'platform': KunjingAiPlatform.name,
      'platformSupported': isPlatformSupported,
      // iOS 自 M1 起计入支持范围（有 system 通道）。语音两屏是否可用另有
      // `voiceSupported`，客服判断「这台机能不能用同传」要看那一项。
      'supportedPlatforms': const ['android', 'ios'],
      'voiceSupported': KunjingAiPlatform.voiceSupported,
      'deviceRamMb': s.deviceRamMb,
      'cacheSize': s.cacheSize,
      'packages': packages,
      'gms': await _probeGms(),
      // 明确写 null，而不是省略字段：客服一眼看出「本来就没有授权这回事」
      'license': null,
    };
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  /// 是否装了 GMS（三态：true / false / null = 通道不可用或超时）。
  ///
  /// 与 `MlKitEngine._probeGms` 打的是同一个通道方法。这里重复一次是为了让
  /// 诊断不依赖引擎实例（引擎可能还没建、或已 dispose）。
  static Future<bool?> _probeGms() async {
    try {
      return await const MethodChannel('kunjingai/system')
          .invokeMethod<bool>('hasGms')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// 更新品牌 / 宫格 / 色板 / 顶栏配置，当场生效。
  ///
  /// 只传想改的那一项即可，未传的沿用上一次的值：
  /// ```dart
  /// KunjingAiTranslateKit.configure(brand: KunjingAiBrand(accent: Colors.teal));
  /// ```
  ///
  /// 四个维度分别管：
  ///   * [brand]   —— 主色 / 字号刻度 / 深浅色
  ///   * [grid]    —— 六宫格的列数、卡高、间距、圆角
  ///   * [palette] —— 7 个底色与文字色（客户界面是纯黑 / 深灰时才需要）
  ///   * [chrome]  —— 顶栏归谁画（客户自己画 AppBar 时传 `KunjingAiTopNav.none`）
  static void configure({
    KunjingAiBrand? brand,
    KunjingAiGrid? grid,
    KunjingAiPalette? palette,
    KunjingAiChrome? chrome,
  }) {
    KunjingAiTheme.apply(
      KunjingAiTheme.config.value.copyWith(
        brand: brand,
        grid: grid,
        palette: palette,
        chrome: chrome,
      ),
    );
  }

  /// 恢复默认外观（去掉客户品牌色）。
  static void resetAppearance() {
    KunjingAiTheme.apply(const KunjingAiConfig());
  }

  /// 注入宿主的外设状态端口（见 [DevicePort]）；传 null 表示摘掉。
  ///
  /// SDK 不带蓝牙实现：客户 App 没有外设就别调，六页一律按「没有外接设备」处理，
  /// 功能不受影响（首页设备卡自动降级）。接了硬件才需要实现 [DevicePort]：
  ///
  /// ```dart
  /// KunjingAiTranslateKit.attachDevice(MyBlePort());   // MyBlePort extends ChangeNotifier implements DevicePort
  /// ```
  ///
  /// 装配之前调用也不会丢：先存进待注入槽，`initialize()` 完成后自动挂上。
  static void attachDevice(DevicePort? port) {
    if (_state != null) {
      _state!.attachDevice(port);
      return;
    }
    _pendingDevice = port;
  }

  static DevicePort? _pendingDevice;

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

/// 跟随宿主 `MaterialApp` 的 locale 切换界面语言。
///
/// 为什么不是给客户一个 `setUiLanguage()` 让他们自己调：客户 App 的语言是
/// 系统设置（或他们自己的设置页）决定的，宿主只有一个真源。我们跟着走，
/// 就不会出现「客户 App 切了英文，SDK 里还是中文」这种最难解释的状态。
///
/// 联动只做一件事：四个翻译屏的**源语言**改成新界面语言。界面是英文，
/// 进来默认「英语 → 中文」，用户不用每屏再选一次。
class _LocaleSync extends StatefulWidget {
  const _LocaleSync({required this.child});

  final Widget child;

  @override
  State<_LocaleSync> createState() => _LocaleSyncState();
}

class _LocaleSyncState extends State<_LocaleSync> {
  String? _seen;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 取**解析后**的语言码：宿主 locale 不在 14 种表内时这里已经是 en ——
    // 和界面文案用的同一口径，不会出现「界面英文、语种对按表外语种算」。
    final code = AppStrings.of(context).locale.languageCode;
    final prev = _seen;
    _seen = code;
    // 首次挂载不联动：那会把用户上次手动选的语种对覆盖掉。
    if (prev == null || prev == code) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 落到帧外：didChangeDependencies 期间 notifyListeners 会撞上
      // 「build 期间不能 setState」。
      AppScope.of(context).syncDefaultLangPair(code);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 前后台切换的挂载点：回前台时对一次下载进度。
///
/// 为什么挂在 widget 树上，而不是 `initialize()` 里 `addObserver`：SDK 可能
/// 在同一进程里被装多次（客户热重启 / 测试重复装配），挂在树上随 widget
/// 生命周期来去，不会留下野 observer；`initialize()` 里加的没人摘得掉。
class _LifecycleSync extends StatefulWidget {
  const _LifecycleSync({required this.state, required this.child});

  final AppState state;
  final Widget child;

  @override
  State<_LifecycleSync> createState() => _LifecycleSyncState();
}

class _LifecycleSyncState extends State<_LifecycleSync>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 前后台切换本身要留一行：24 小时锁屏场景里，「用户什么时候退的、什么时候
    // 回来的」是判断「进程被冻结多久」的唯一依据（安卓 release 包原本没有任何
    // 现场证据）。两个打点都很便宜（单线程文件 append）。
    if (state == AppLifecycleState.paused) {
      unawaited(diagLog('[app] 退后台'));
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    unawaited(diagLog('[app] 回前台'));
    // 后台期间 iOS 由系统守护进程替我们下，Dart 一个事件都收不到 —— 回前台
    // 必须主动拉一次原生快照，否则进度条停在切走那一刻，用户以为卡死了。
    unawaited(widget.state.onAppResumed());
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
