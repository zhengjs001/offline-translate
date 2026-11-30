import 'dart:async';

import 'package:flutter/material.dart';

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

  bool get deviceConnected => _deviceConnected;
  bool get resourcesReady => _pkgs.values.every((s) => s == PkgStatus.done);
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
    notifyListeners();
  }

  void setAppLang(AppLang lang) {
    _appLang = lang;
    notifyListeners();
  }

  void markEnteredResViaGate() => _enteredResViaGate = true;
  void clearEnteredResViaGate() => _enteredResViaGate = false;

  void startDownload(String id) {
    if (!_pkgs.containsKey(id) || _pkgs[id] == PkgStatus.done) return;
    _pkgs[id] = PkgStatus.downloading;
    _progress[id] = 0;
    _downloadEverStarted = true;
    _ensureTicker();
    notifyListeners();
  }

  void batchDownload() {
    for (final id in _pkgs.keys.toList()) {
      if (_pkgs[id] == PkgStatus.idle) startDownload(id);
    }
  }

  void pause(String id) {
    if (_pkgs[id] != PkgStatus.downloading) return;
    _pkgs[id] = PkgStatus.paused;
    notifyListeners();
  }

  void resume(String id) {
    if (_pkgs[id] != PkgStatus.paused) return;
    _pkgs[id] = PkgStatus.downloading;
    _ensureTicker();
    notifyListeners();
  }

  void cancelDownload(String id) {
    _pkgs[id] = PkgStatus.idle;
    _progress[id] = 0;
    notifyListeners();
  }

  void removePackage(String id) {
    _pkgs[id] = PkgStatus.idle;
    _progress[id] = 0;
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

  /// 写历史：同 key 只保留一条（TC-CM-05 拍照去重）。
  void addHistory(HistoryEntry entry) {
    if (_history.any((h) => h.key == entry.key)) return;
    _history.insert(0, entry);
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
