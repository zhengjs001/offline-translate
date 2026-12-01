import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../engine/model_downloader.dart';
import 'device_tier.dart';
import 'prefs.dart';

/// 资源包状态（原型 pkgs[k].status: idle / dl / paused / done）。
enum PkgStatus { idle, downloading, paused, done }

/// 界面语言选项（原型 LANG_APP_OPTS：跟随系统 / 简体中文 / English）。
enum AppLang { follow, zh, en }

class HistoryEntry {
  final String type; // listen / text / camera / face
  final String summary;
  final String meta;
  final String src;
  final String mt;
  final String key; // 去重键

  const HistoryEntry({
    required this.type,
    required this.summary,
    required this.meta,
    required this.src,
    required this.mt,
    required this.key,
  });

  /// 短键名压缩存档体积（历史可达 200 条，长键名会让 JSON 明显膨胀）。
  Map<String, dynamic> toJson() => {
        'k': key,
        't': type,
        'su': summary,
        'm': meta,
        's': src,
        'mt': mt,
      };

  /// 容错解析：字段缺失取空串，由调用方按 key 过滤掉无效行。
  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
        type: j['t'] as String? ?? 'text',
        summary: j['su'] as String? ?? '',
        meta: j['m'] as String? ?? '',
        src: j['s'] as String? ?? '',
        mt: j['mt'] as String? ?? '',
        key: j['k'] as String? ?? '',
      );
}

/// W4 全局桩状态源：设备连接 / 资源包 / 主题语言 / 历史 / 下载锁。
/// 一期默认「未连接 / 未下载」对齐原型；二期替换为真实仓库与门控实现。
class AppState extends ChangeNotifier {
  bool _deviceConnected = false;
  final Map<String, PkgStatus> _pkgs = {'asr': PkgStatus.idle, 'tts': PkgStatus.idle};
  final Map<String, double> _progress = {'asr': 0, 'tts': 0};
  final List<HistoryEntry> _history = [];
  /// 各翻译屏语种对（route → (srcCode, tgtCode)），对齐原型按角色存储。
  final Map<String, (String src, String tgt)> _langPairs = {};
  ThemeMode _themeMode = ThemeMode.light;
  AppLang _appLang = AppLang.follow;
  bool _enteredResViaGate = false;
  bool _downloadEverStarted = false;
  /// 我的页缓存占用（原型首屏 24.8 MB，清除后 0 MB）。
  double _cacheMB = 24.8;
  Timer? _ticker;

  /// 二期 W8：注入真实下载引擎后，状态与进度由引擎驱动；
  /// 未注入（测试 / golden / 一期回归）时退回 350ms 模拟进度。
  ModelDownloader? _downloader;
  StreamSubscription<DlTask>? _dlSub;
  /// UI 包 id（asr/tts）→ 引擎任务 id（index 中的完整包 id）。
  Map<String, String> _idMap = const {};
  /// 引擎任务 id → UI 包 id（监听端反查）。
  Map<String, String> _revIdMap = const {};

  // ---------------------------------------------------------------------------
  // 跨启动持久化（主题 / 界面语言 / 各屏语种对 / 翻译历史）
  //
  // 一期这些全是内存桩，冷启动一律回到默认值；二期接 SharedPreferences，
  // 变更即写。资源包状态不在这里——它由下载引擎的 `_tasks.json` 负责。
  // ---------------------------------------------------------------------------
  static const _kTheme = 'ui.themeMode';
  static const _kAppLang = 'ui.appLang';
  static const _kLangPairs = 'ui.langPairs';
  static const _kHistory = 'app.history';

  /// 历史条数上限：超出后丢弃最旧的，避免存档无界增长。
  static const maxHistoryEntries = 200;

  KeyValueStore? _store;

  /// 恢复上次退出时的界面偏好与历史。
  ///
  /// 存档损坏时按全新安装处理，绝不因为一个坏 JSON 让 App 起不来。
  Future<void> bindStore(KeyValueStore store) async {
    _store = store;
    try {
      final theme = await store.read(_kTheme);
      _themeMode = switch (theme) {
        'dark' => ThemeMode.dark,
        'light' => ThemeMode.light,
        'system' => ThemeMode.system,
        _ => _themeMode,
      };
      final lang = await store.read(_kAppLang);
      _appLang = AppLang.values.firstWhere(
        (e) => e.name == lang,
        orElse: () => _appLang,
      );
      _langPairs
        ..clear()
        ..addAll(_decodeLangPairs(await store.read(_kLangPairs)));
      _history
        ..clear()
        ..addAll(_decodeHistory(await store.read(_kHistory)));
    } catch (_) {
      // 存档损坏：保持默认值。
    }
    notifyListeners();
  }

  Map<String, (String, String)> _decodeLangPairs(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    final out = <String, (String, String)>{};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    for (final e in decoded.entries) {
      final v = e.value;
      if (v is Map && v['s'] is String && v['t'] is String) {
        out[e.key.toString()] = (v['s'] as String, v['t'] as String);
      }
    }
    return out;
  }

  List<HistoryEntry> _decodeHistory(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final out = <HistoryEntry>[];
    for (final e in decoded) {
      if (e is! Map) continue;
      final h = HistoryEntry.fromJson(e.cast<String, dynamic>());
      if (h.key.isEmpty) continue; // 无去重键的记录无法参与去重，直接丢弃
      out.add(h);
      if (out.length >= maxHistoryEntries) break;
    }
    return out;
  }

  /// 落盘失败不打断交互（磁盘满 / 权限异常），下次变更会再试一次。
  void _save(String key, String value) {
    final store = _store;
    if (store == null) return;
    unawaited(store.write(key, value).catchError((Object _) {}));
  }

  void _saveHistory() {
    _save(_kHistory, jsonEncode(_history.map((h) => h.toJson()).toList()));
  }

  void _saveLangPairs() {
    _save(
      _kLangPairs,
      jsonEncode({
        for (final e in _langPairs.entries) e.key: {'s': e.value.$1, 't': e.value.$2},
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // 机型档位（03 §7.2）：4GB 机装得下也跑不动 ORT 推理，得在下载前拦住。
  //
  // 原型没有「设备不支持」这种 UI，所以不加禁用态，复用已有的拦截 + toast：
  // 点下载时判一次，不满足就提示，卡片保持原样。这样 golden 不受影响。
  // ---------------------------------------------------------------------------
  int? _deviceRamMb;
  Map<String, int> _minRamByUiId = const {};

  /// 最近一次下载被拦下的原因（`ram`）；成功或未拦截时为 null。
  String? lastDownloadBlock;

  int? get deviceRamMb => _deviceRamMb;

  /// 注入设备物理内存与各包门槛（main 启动时按 index 计算后调用）。
  void configureDeviceLimits({
    required int ramMb,
    required Map<String, int> minRamByUiId,
  }) {
    _deviceRamMb = ramMb;
    _minRamByUiId = minRamByUiId;
    notifyListeners();
  }

  /// 该包在当前机型上能否运行。
  ///
  /// 未探测到内存时一律放行：老 ROM 或通道异常都可能拿不到值，
  /// 不能因为探测失败就把功能锁死。
  bool canRun(String uiId) {
    final ram = _deviceRamMb;
    if (ram == null) return true;
    return DeviceInfo(ram).canUse(_minRamByUiId[uiId] ?? 0);
  }

  /// 绑定真实下载引擎：把引擎任务映射到 UI 的包 id（asr / tts）。
  /// [idMap] 为 UI id → 引擎任务 id 的映射，缺省同名。
  Future<void> attachDownloader(
    ModelDownloader downloader, {
    Map<String, String> idMap = const {},
  }) async {
    _downloader = downloader;
    _idMap = idMap;
    _revIdMap = {for (final e in idMap.entries) e.value: e.key};
    await downloader.restore();
    _dlSub?.cancel();
    _dlSub = downloader.changes.listen((t) {
      final key = _revIdMap[t.id] ?? t.id;
      if (!_pkgs.containsKey(key)) return;
      _applyTask(key, t);
      notifyListeners();
    });
    // 把恢复出的状态（含 paused 断点）同步到 UI：
    // 只同步 done 会让「杀进程后重启」看起来像从没下过，用户以为白下了。
    for (final entry in idMap.entries) {
      final t = downloader.task(entry.value);
      if (t == null || t.state == DlState.idle) continue;
      _applyTask(entry.key, t);
    }
    notifyListeners();
  }

  bool get hasRealDownloader => _downloader != null;

  /// 已下载资源包的真实占用（MB）。
  ///
  /// 仅 done 态有效：此时 `totalBytes` 已被 manifest 校正为真值，且每个文件
  /// 都按该大小落盘，等价于磁盘占用。未接入引擎（测试 / golden）时返回 null，
  /// 由 UI 回落到原型示例值。
  int? usedMB(String uiId) {
    final t = _downloader?.task(_taskId(uiId));
    if (t == null || t.state != DlState.done || t.totalBytes <= 0) return null;
    return (t.totalBytes / (1024 * 1024)).round();
  }

  /// 引擎任务态 → UI 包状态（下载中 / 暂停 / 完成共用一套映射）。
  void _applyTask(String key, DlTask t) {
    _pkgs[key] = switch (t.state) {
      DlState.idle => PkgStatus.idle,
      DlState.downloading => PkgStatus.downloading,
      DlState.paused => PkgStatus.paused,
      DlState.verifying => PkgStatus.downloading,
      DlState.done => PkgStatus.done,
      DlState.failed => PkgStatus.idle,
    };
    _progress[key] = t.progress * 100;
  }

  /// UI id → 引擎任务 id（未映射时同名）。
  String _taskId(String uiId) => _idMap[uiId] ?? uiId;

  bool get deviceConnected => _deviceConnected;
  bool get resourcesReady => _pkgs.values.every((s) => s == PkgStatus.done);

  /// 指定资源包是否全部就绪（资源门控按屏取子集，见 AppNav.resNeeds）。
  ///
  /// 不在状态表里的包视为「该功能不依赖它」：例如文字翻译依赖的是翻译引擎，
  /// 不是 asr / tts 包。引擎是否可用由页面在用的时候探测并提示，
  /// 不能在这里按「全部包 done」卡死——否则无 GMS 机型会永久进不去。
  bool packagesReady(Set<String> ids) =>
      ids.every((id) => _pkgs[id] == null || _pkgs[id] == PkgStatus.done);

  bool get downloadInProgress =>
      _pkgs.values.any((s) => s == PkgStatus.downloading || s == PkgStatus.paused);
  bool get enteredResViaGate => _enteredResViaGate;
  ThemeMode get themeMode => _themeMode;
  AppLang get appLang => _appLang;
  List<HistoryEntry> get history => List.unmodifiable(_history);
  HistoryEntry? _selectedHistory;
  HistoryEntry? get selectedHistory => _selectedHistory;
  void selectHistory(HistoryEntry entry) {
    _selectedHistory = entry;
    notifyListeners();
  }

  String get cacheSize => _cacheMB == 0 ? '0 MB' : '$_cacheMB MB';

  PkgStatus status(String id) => _pkgs[id] ?? PkgStatus.idle;
  double progress(String id) => _progress[id] ?? 0;

  (String src, String tgt) langPair(String route) =>
      _langPairs[route] ?? ('zh', 'en');

  void setLang(String route, {String? src, String? tgt}) {
    final cur = langPair(route);
    _langPairs[route] = (src ?? cur.$1, tgt ?? cur.$2);
    _saveLangPairs();
    notifyListeners();
  }

  void connectDevice() {
    _deviceConnected = true;
    notifyListeners();
  }

  /// 系统蓝牙开关关闭时断开外设（原型 L1403）。
  void disconnectDevice() {
    _deviceConnected = false;
    notifyListeners();
  }

  void setTheme(ThemeMode mode) {
    _themeMode = mode;
    _save(_kTheme, mode.name);
    notifyListeners();
  }

  void setAppLang(AppLang lang) {
    _appLang = lang;
    _save(_kAppLang, lang.name);
    notifyListeners();
  }

  void markEnteredResViaGate() => _enteredResViaGate = true;
  void clearEnteredResViaGate() => _enteredResViaGate = false;

  /// 开始下载。返回 false 表示被机型档位拦下（页面据此提示）。
  bool startDownload(String id) {
    if (!_pkgs.containsKey(id) || _pkgs[id] == PkgStatus.done) return true;
    if (!canRun(id)) {
      lastDownloadBlock = 'ram';
      notifyListeners();
      return false;
    }
    lastDownloadBlock = null;
    _pkgs[id] = PkgStatus.downloading;
    _progress[id] = 0;
    _downloadEverStarted = true;
    // 二期：有真实引擎则交给引擎；否则退回模拟进度（一期回归 / 测试）。
    if (_downloader != null) {
      final t = _downloader!.task(_taskId(id));
      if (t != null) {
        _downloader!.start(_taskId(id));
      } else {
        // 没有对应任务定义（如源未配置）：保持 idle，避免 UI 卡在假进度。
        _pkgs[id] = PkgStatus.idle;
      }
    } else {
      _ensureTicker();
    }
    notifyListeners();
    return true;
  }

  void batchDownload() {
    for (final id in _pkgs.keys.toList()) {
      if (_pkgs[id] == PkgStatus.idle) startDownload(id);
    }
  }

  void pause(String id) {
    if (_pkgs[id] != PkgStatus.downloading) return;
    _pkgs[id] = PkgStatus.paused;
    _downloader?.pause(_taskId(id));
    notifyListeners();
  }

  void resume(String id) {
    if (_pkgs[id] != PkgStatus.paused) return;
    _pkgs[id] = PkgStatus.downloading;
    if (_downloader != null && _downloader!.task(_taskId(id)) != null) {
      _downloader!.start(_taskId(id));
    } else {
      _ensureTicker();
    }
    notifyListeners();
  }

  void cancelDownload(String id) {
    _pkgs[id] = PkgStatus.idle;
    _progress[id] = 0;
    _downloader?.cancel(_taskId(id));
    notifyListeners();
  }

  void removePackage(String id) {
    _pkgs[id] = PkgStatus.idle;
    _progress[id] = 0;
    unawaited(_downloader?.remove(_taskId(id)) ?? Future<void>.value());
    notifyListeners();
  }

  bool get shouldShowAllDone =>
      _downloadEverStarted && !downloadInProgress && resourcesReady && _enteredResViaGate;

  void _ensureTicker() {
    if (_ticker != null) return;
    _ticker = Timer.periodic(const Duration(milliseconds: 350), (_) {
      var any = false;
      for (final id in _pkgs.keys.toList()) {
        if (_pkgs[id] != PkgStatus.downloading) continue;
        any = true;
        final next = (_progress[id] ?? 0) + 5;
        if (next >= 100) {
          _pkgs[id] = PkgStatus.done;
          _progress[id] = 100;
        } else {
          _progress[id] = next;
        }
      }
      if (!any) {
        _ticker?.cancel();
        _ticker = null;
      }
      notifyListeners();
    });
  }

  /// 写历史：同 key 只保留一条（TC-CM-05 拍照去重）；超上限丢最旧的。
  void addHistory(HistoryEntry entry) {
    if (_history.any((h) => h.key == entry.key)) return;
    _history.insert(0, entry);
    if (_history.length > maxHistoryEntries) {
      _history.removeRange(maxHistoryEntries, _history.length);
    }
    _saveHistory();
    notifyListeners();
  }

  void clearCache() {
    _cacheMB = 0;
    notifyListeners();
  }

  /// 测试辅助：一键置为「已连接 + 资源就绪」，跳过门控。
  void prepareReady() {
    _deviceConnected = true;
    for (final id in _pkgs.keys.toList()) {
      _pkgs[id] = PkgStatus.done;
      _progress[id] = 100;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _dlSub?.cancel();
    super.dispose();
  }
}

/// 状态注入作用域：全屏共享一份 AppState。
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
      : super(notifier: state);

  static AppState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope 未找到：页面必须在 OfflineTranslateApp 内');
    return scope!.notifier!;
  }
}
