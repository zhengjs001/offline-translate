import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../api/kunjingai_platform.dart';
import '../engine/model_downloader.dart';
import '../engine/asr/asr_service.dart';
import '../engine/mt/legacy_mt_pack.dart';
import '../engine/mt/qwen3_translator.dart';
import '../engine/translator_engine.dart';
import '../engine/tts/tts_router.dart';
import 'app_wipe.dart';
import 'device_port.dart';
import 'device_tier.dart';
import 'app_links.dart';
import 'download_foreground.dart';
import 'lang_download_hub.dart';
import 'lang_retry_queue.dart';
import 'languages.dart';
import 'network_watch.dart';
import 'prefs.dart';
import 'promo_shots.dart';
import 'screen_awake.dart';

/// 资源包状态（原型 pkgs[k].status: idle / dl / paused / done）。
enum PkgStatus { idle, downloading, paused, verifying, done }

/// 翻译引擎（2026-12-10 起只剩一个）。
///
/// ML Kit Translate / Qwen3-1.7B / int8 / int8g 均已删除，保留枚举是为了
/// 兼容既有类型引用（`Languages.forEngine` 等），不再表示「可选引擎」。
/// `name` 就是 `Languages` 用的引擎标识，两边必须同一套词。
enum MtEngine {
  qwen3;

  String get id => name;

  /// 界面显示名（产品名不翻译）。
  String get label => 'Qwen3-0.6B';
}

/// 切换引擎后语种对被改动的结果，供 UI 生成一次提示。
class MtSwitchOutcome {
  /// 新引擎完全不支持的语种（只能回退默认，必须指名告知）。
  final List<String> dropped;

  /// 静默映射过的语种（`no→nb` 这类有对等项的，用户无感，只记日志）。
  final List<String> mapped;

  const MtSwitchOutcome({this.dropped = const [], this.mapped = const []});

  bool get changed => dropped.isNotEmpty || mapped.isNotEmpty;
}

/// 界面语言选项：跟随系统 + 14 种界面语言。
///
/// 顺序即「我的 → 语言」列表顺序（简体中文、English 后接 12 种新增语言）。
/// 持久化存 `name`，老的 `follow` / `zh` / `en` 值原样兼容。
enum AppLang {
  follow('', ''),
  zh('zh', '简体中文'),
  en('en', 'English'),
  ja('ja', '日本語'),
  ko('ko', '한국어'),
  es('es', 'Español'),
  pt('pt', 'Português'),
  fr('fr', 'Français'),
  zhHant('zh-Hant', '中文繁體'),
  ar('ar', 'العربية'),
  de('de', 'Deutsch'),
  it('it', 'Italiano'),
  ru('ru', 'Русский'),
  th('th', 'ไทย'),
  vi('vi', 'Tiếng Việt');

  const AppLang(this.code, this.nativeName);

  /// 语言码（`zh-Hant` 是唯一带脚本的写法）。[follow] 为空串。
  final String code;

  /// 本族语写法（语言列表右侧那列）：日本語 / 한국어 / Español …
  final String nativeName;

  /// App 内文案语言列表里的 key 后缀：`langApp.<name>`。
  String get key => name;

  /// 传给 `MaterialApp.locale` 的值；[follow] 返回 null（由宿主决定跟随谁）。
  Locale? get locale => switch (this) {
        follow => null,
        zhHant => const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        _ => Locale(code),
      };
}

/// 拍照历史里的一块译文（归一化包围盒 + 译文）。
///
/// 只存渲染「拍照后」所需的四要素，不依赖 domain 层的结果类型 ——
/// `core` 被 `domain` 引用，反向再引用会形成循环。
class HistoryShotBlock {
  final double left, top, width, height;
  final String mt;

  /// 原文走向与 RTL 标记（历史兼容旧存档：缺省 0 / false）。
  final int angle;
  final bool rtl;

  const HistoryShotBlock({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.mt,
    this.angle = 0,
    this.rtl = false,
  });

  Map<String, dynamic> toJson() => {
        'l': left, 't': top, 'w': width, 'h': height, 'm': mt,
        'a': angle, 'r': rtl,
      };

  static HistoryShotBlock fromJson(Map<String, dynamic> j) => HistoryShotBlock(
        left: (j['l'] as num?)?.toDouble() ?? 0,
        top: (j['t'] as num?)?.toDouble() ?? 0,
        width: (j['w'] as num?)?.toDouble() ?? 0,
        height: (j['h'] as num?)?.toDouble() ?? 0,
        mt: (j['m'] as String?) ?? '',
        angle: (j['a'] as num?)?.toInt() ?? 0,
        rtl: (j['r'] as bool?) ?? false,
      );
}

/// 一条会话记录里的一句话（原文 + 译文 + 左右侧）。
///
/// 同传听译一次会话会攒下多个气泡，面对面还会左右分侧；只存一条 src/mt
/// 的话，记录详情只能退化成「一段原文 + 一段译文」的双卡，跟原型对不上。
class HistoryLine {
  final String src;
  final String mt;

  /// 面对面用：true = 右侧说话人（原型 `.face-row.right`）。
  final bool right;

  /// [mt] 是哪种语言。
  ///
  /// 面对面是双向的：左侧那行译文是目标语，右侧那行译文是源语。只靠记录里的
  /// 一对 srcLang/tgtLang 推不出来，而播报必须知道语言（中文文本配英文音素表
  /// 合成为空，表现为「没有可播报的内容」）。旧存档没有这个字段，由调用方按
  /// 「right ? srcLang : tgtLang」兜底。
  final String? mtLang;

  const HistoryLine({
    required this.src,
    required this.mt,
    this.right = false,
    this.mtLang,
  });

  Map<String, dynamic> toJson() => {
        's': src,
        'm': mt,
        if (right) 'r': true,
        if (mtLang != null) 'l': mtLang,
      };

  static HistoryLine fromJson(Map<String, dynamic> j) => HistoryLine(
        src: (j['s'] as String?) ?? '',
        mt: (j['m'] as String?) ?? '',
        right: (j['r'] as bool?) ?? false,
        mtLang: j['l'] as String?,
      );

  /// 这一行译文的语言：优先用存下来的，旧存档按侧别推。
  String langOf({required String srcLang, required String tgtLang}) =>
      mtLang ?? (right ? srcLang : tgtLang);
}

class HistoryEntry {
  final String type; // listen / text / camera / face
  final String summary;
  final String meta;
  final String src;
  final String mt;
  final String key; // 去重键

  /// 逐句内容。为空时调用方用 [src]/[mt] 兜成单句（旧存档兼容）。
  final List<HistoryLine> lines;

  /// 记录自己的语言对（ISO 639-1）。详情页顶部胶囊按记录展示，
  /// 不能读当前页面的选择——用户可能已经换成别的语种了。
  final String srcLang, tgtLang;

  /// 拍照原文图片在 App 私有目录下的绝对路径（W11）。
  ///
  /// 只有真实拍摄成功才有值；示例图 / 降级路径为 null，历史详情据此
  /// 决定是否渲染「拍照前 / 拍照后」对比区（无图时保持原型布局）。
  final String? imagePath;

  /// 译文原地替换后的图片路径。有值时历史详情直接展示它，所见即当时所存。
  final String? renderedPath;

  /// 逐块译文（含位置），用于在历史详情里重建「拍照后」的叠加效果（旧存档降级）。
  final List<HistoryShotBlock> blocks;

  /// 原图像素尺寸（不知道时为 0）。
  ///
  /// 记下来是为了让历史详情能用 `AspectRatio(imageW / imageH)` 精确复现
  /// 图片框：此时 `BoxFit.contain` 的绘制矩形正好等于外框，包围盒可以直接
  /// 按外框换算，不需要再猜长宽比。
  final int imageW, imageH;

  /// 记录创建时刻（本地毫秒时间戳）。0 = 旧存档没存，列表只能退回 [meta] 里的时间。
  final int createdAt;

  const HistoryEntry({
    required this.type,
    required this.summary,
    required this.meta,
    required this.src,
    required this.mt,
    required this.key,
    this.lines = const [],
    this.srcLang = 'zh',
    this.tgtLang = 'en',
    this.imagePath,
    this.renderedPath,
    this.blocks = const [],
    this.imageW = 0,
    this.imageH = 0,
    this.createdAt = 0,
  });

  /// 渲染用：有逐句数据就用它，否则退化成单句。
  List<HistoryLine> get effectiveLines =>
      lines.isNotEmpty ? lines : [HistoryLine(src: src, mt: mt)];

  /// 短键名压缩存档体积（历史可达 200 条，长键名会让 JSON 明显膨胀）。
  Map<String, dynamic> toJson() => {
        'k': key,
        't': type,
        'su': summary,
        'm': meta,
        's': src,
        'mt': mt,
        if (imagePath != null && imagePath!.isNotEmpty) 'img': imagePath,
        if (renderedPath != null && renderedPath!.isNotEmpty) 'rp': renderedPath,
        if (imageW > 0) 'iw': imageW,
        if (imageH > 0) 'ih': imageH,
        if (blocks.isNotEmpty) 'b': blocks.map((b) => b.toJson()).toList(),
        if (lines.isNotEmpty) 'ln': lines.map((l) => l.toJson()).toList(),
        if (srcLang != 'zh') 'sl': srcLang,
        if (tgtLang != 'en') 'tl': tgtLang,
        if (createdAt > 0) 'ts': createdAt,
      };

  /// 容错解析：字段缺失取空串，由调用方按 key 过滤掉无效行。
  factory HistoryEntry.fromJson(Map<String, dynamic> j) {
    final img = j['img'] as String?;
    return HistoryEntry(
      type: j['t'] as String? ?? 'text',
      summary: j['su'] as String? ?? '',
      meta: j['m'] as String? ?? '',
      src: j['s'] as String? ?? '',
      mt: j['mt'] as String? ?? '',
      key: j['k'] as String? ?? '',
      imagePath: (img == null || img.isEmpty) ? null : img,
      renderedPath: j['rp'] as String?,
      imageW: (j['iw'] as num?)?.toInt() ?? 0,
      imageH: (j['ih'] as num?)?.toInt() ?? 0,
      blocks: ((j['b'] as List?) ?? const [])
          .map((e) => HistoryShotBlock.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
      lines: ((j['ln'] as List?) ?? const [])
          .map((e) => HistoryLine.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
      srcLang: (j['sl'] as String?) ?? 'zh',
      tgtLang: (j['tl'] as String?) ?? 'en',
      createdAt: (j['ts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// W4 全局桩状态源：设备连接 / 资源包 / 主题语言 / 历史 / 下载锁。
/// 一期默认「未连接 / 未下载」对齐原型；二期替换为真实仓库与门控实现。
class AppState extends ChangeNotifier {
  AppState() {
    // 这里**不再**给 `AsrService.onBeforeHeavyLoad` 挂「卸载 Qwen3」。
    //
    // 上一版为了省内存让 ASR 与 MT 互相让位，结果两者在同一页里会打乒乓：
    // ASR 加载 → 卸载 Qwen3 → 页面翻译前又加载 Qwen3 → 卸载 ASR → 下一页/下一次
    // 说话再反过来……每轮都是 750 MB 级的 mmap + close，真机直接闪退。
    // 而且语音页现在跟随用户所选引擎（Qwen3），ASR 与 MT **本来就该同时驻留**，
    // 让位等于把这个组合判死刑。
    //
    // 现在的策略是「**离开才还**」：语音页期间两者共存（约 1.83 GB，靠
    // `resolveMtEngine` 的内存闸 + 资源页提示把关），全部语音页走掉之后再
    // 由 [_onVoiceUiIdle] 决定要不要把 ASR 的 1.05 GB 收回去。
    AsrService.onVoiceUiIdle = _onVoiceUiIdle;
  }

  /// 最后一个语音页离开。只剩 Qwen3 一个引擎，它不占 ASR 的内存，
  /// 所以语音页走光后可以把 ASR 的 1.05 GB 收回去。
  ///
  /// 延迟再动手：同传听译 ↔ 面对面 互跳时，旧页 `dispose` 可能先于新页
  /// `initState`，那一刻计数会归零。立刻卸就等于每次换页白等 5 秒重载。
  /// 定时器到点时再确认一次 [AsrService.voiceUiActive]，新页已经进来了就跳过。
  ///
  /// 12 秒（原 3 秒）：实际使用里去资源页看一眼下载进度、回个消息再回来是常态，
  /// 3 秒窗口挡不住，而重载一次要 3.5~4.1 秒 —— 那段空白里用户说话全白说，
  /// 表现就是「进去说了两句话一个字都没有」。12 秒既覆盖「快速去回」，
  /// 又不会让 1.05 GB 在后台长期占着。
  Future<void> _onVoiceUiIdle() async {
    _voiceIdleTimer?.cancel();
    _voiceIdleTimer = Timer(const Duration(seconds: 12), () {
      if (AsrService.voiceUiActive) return;
      unawaited(AsrService.instance.unload(reason: 'voice-idle'));
    });
  }

  Timer? _voiceIdleTimer;

  bool _deviceConnected = false;

  /// 宿主注入的外设状态端口（见 [DevicePort]）。
  ///
  /// **SDK 不带蓝牙实现**：客户 App 没有外设时这里是 null，六页一律按「没有
  /// 外接设备」处理，功能不受影响。译了么自己在 `main()` 里注入 [BtService]。
  /// 这里也不负责 start()：纯 widget 测试不装原生通道，只有宿主装配时才启动。
  DevicePort? _device;

  /// 挂上/摘掉宿主的外设端口（传 null 表示摘掉）。
  ///
  /// 会摘掉旧端口的监听再挂新的：宿主换端口（比如从桩切到真实蓝牙）时不会
  /// 留下一条指向旧对象的监听。
  void attachDevice(DevicePort? port) {
    if (identical(port, _device)) return;
    _device?.removeListener(_onDeviceChanged);
    _device = port;
    _device?.addListener(_onDeviceChanged);
    notifyListeners();
  }

  void _onDeviceChanged() => notifyListeners();

  /// 宿主注入的外设端口；null 表示宿主没接（客户 App 的常态）。
  DevicePort? get device => _device;

  /// 必装资源包（听译 / 面对面依赖）。
  ///
  /// MT 不在这里：它是「三选一」的引擎选择，用户可能永远不装 Qwen 包，
  /// 把它算进「资源就绪」会让下载完成提示与门控永远等不到。
  static const requiredPkgIds = {'asr', 'tts'};

  /// 包状态表。初始四个键是「一期固定四包」的默认值；TTS 拆成多个包后
  /// （中文 / 多语种），额外条目由 `attachDownloader` 按 idMap 动态补进来 ——
  /// 不能在这里写死，否则新包的状态回调会被下面的 containsKey 拦掉。
  final Map<String, PkgStatus> _pkgs = {
    'asr': PkgStatus.idle,
    'tts': PkgStatus.idle,
    'mt1': PkgStatus.idle,
  };
  final Map<String, double> _progress = {'asr': 0, 'tts': 0, 'mt1': 0};
  /// 每个包最近一次速度采样：`(采样时刻, 已下字节)`（按 UI 包 id 存）。
  final Map<String, ({DateTime at, int bytes})> _speedSample = {};
  /// 指数平滑后的下载速度（字节/秒）；只在 downloading 态有效。
  final Map<String, double> _speedBps = {};
  final List<HistoryEntry> _history = [];
  /// 各翻译屏语种对（route → (srcCode, tgtCode)），对齐原型按角色存储。
  final Map<String, (String src, String tgt)> _langPairs = {};
  ThemeMode _themeMode = ThemeMode.light;
  AppLang _appLang = AppLang.follow;
  bool _enteredResViaGate = false;
  bool _downloadEverStarted = false;

  /// App 实际占用字节数。进入「我的」页时测一次真实值（原来写死 24.8 MB，
  /// 用户点「清除」看到数字掉到 0，其实一个字节都没删）。
  int _dataBytes = 0;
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
  static const _kConsent = 'legal.consent';
  static const _kLangPairs = 'ui.langPairs';
  static const _kHistory = 'app.history';
  static const _kMtEngine = 'mt.engine';

  /// 历史条数上限：超出后丢弃最旧的，避免存档无界增长。
  static const maxHistoryEntries = 200;

  KeyValueStore? _store;

  /// 用户已同意的协议版本（null = 从未同意，首启会拦在同意页）。
  String? _consentVersion;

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
      _consentVersion = await store.read(_kConsent);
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
      final mt = await store.read(_kMtEngine);
      // 历史存档里的 `mlkit` 映射成唯一的 Qwen3：老用户升级后不能落空。
      _mtEngine = MtEngine.values.firstWhere(
        (e) => e.name == mt,
        orElse: () => MtEngine.qwen3,
      );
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

  /// 下载中途失败（引擎 failed 态）的信息，供资源页弹一次提示。
  ///
  /// 失败在 `_applyTask` 里原本被静默映射成 idle，用户只看到按钮回到「下载」，
  /// 不知道是断网、服务端拒绝还是文件损坏。这里把引擎错误码带出来。
  String? lastDownloadFailure;      // 引擎错误码：io / http_xxx / sha / manifest_xxx
  String? lastDownloadFailureId;    // 对应 UI 包 id
  int _failureSeq = 0;
  /// 每次「新一轮下载中的新失败」+1，**由资源页弹完提示后清零**。
  ///
  /// 清零点必须在 AppState 而不是页面 State：本字段活到进程结束，而页面
  /// `_seenFailureSeq` 随页面销毁归零。两者生命周期不一致时，只要本次进程里
  /// 失败过一次，之后每次进资源页都会被判成「新失败」重播 —— 这正是用户在
  /// 22 号文档里报的「全部下载完了还提示无网络」。所以语义定为「提示一次即消费」。
  int get failureSeq => _failureSeq;

  /// 资源页展示完失败提示后调用，把序号归零。
  ///
  /// 只清序号，保留 `lastDownloadFailure`（诊断/日志还要读）。不清零会让同一次
  /// 历史失败在后续每次进页面时重播。
  void consumeDownloadFailure() => _failureSeq = 0;
  /// 只有点下载 / 续传时才解锁一次失败提示；restart 恢复的旧失败态不弹。
  bool _failureArmed = false;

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

  /// 该包的内存门槛（MB，**已按平台折算成本机口径**）；0 = 未配置或内存未知。
  ///
  /// UI 的「需 6 GB」必须读这个值：index 里写的是安卓口径，iOS 要乘 0.6，
  /// 直接显示原始值会在一台跑得动的 iPhone 上写「需 6 GB」。
  int ramNeedMb(String uiId) {
    final raw = _minRamByUiId[uiId] ?? 0;
    final ram = _deviceRamMb;
    if (raw <= 0 || ram == null) return 0;
    return DeviceInfo(ram).effectiveMinRamMb(raw);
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

  /// 某语种要出声，需要哪些 UI 包就绪（方案 B §2.1：按语种自动路由，用户不选引擎）。
  ///
  /// 中文与 31 语种**已经合包**成 `tts.all`，UI 上只有一个包 `tts`，所以两条
  /// 路由返回同一个集合 —— 装好这一个包，32 种语种全部可播。
  /// 返回的是 **UI id** 而不是包 id：`_pkgs` 的键来自 `buildUiIdMap` 的 key，
  /// 合包后那里只有 `tts`（`default: true` 那条接管别名），写 `tts.all` 会永远
  /// 查不到、导致外语播报被静默判成「未就绪」。
  /// - 不支持的 29 种 → 空集。空集**不等于**「可以播」，所以 [canSpeakLang] 会
  ///   单独把「不支持」判成 false，避免调用方只看到「依赖已满足」就放行。
  /// - [TtsRoute.system] → 也是空集，但含义相反：**真的不需要任何包**。系统
  ///   发音人在系统进程里，App 不装任何资源。两者的区别由 [canSpeakLang] 按
  ///   路由判，不靠集合是否为空 —— 这正是当初留的那个坑，别再踩一遍。
  Set<String> requiredForLang(String lang) => switch (resolveTtsRoute(lang)) {
        TtsRoute.zh => const {'tts'},
        TtsRoute.multi => const {'tts'},
        TtsRoute.system => const {},
        TtsRoute.unsupported => const {},
      };

  /// 该语种现在能不能播（路由支持 + 机型放行 + 包已就绪）。
  ///
  /// 注意 `_pkgs` 里可能没有这个 key（index 没配这个包）—— 那种情况视为「未就绪」，
  /// 否则会放行到一个永远不会出声的路径上。
  bool canSpeakLang(String lang) {
    final route = resolveTtsRoute(lang);
    // 系统发音人不需要资源包，只问本机装没装这个语种的声音。
    if (route == TtsRoute.system) return true;
    if (route == TtsRoute.unsupported) return false;
    // 整机内存不够（安卓 < 5 GB，从 index 的 `tts.all.minDeviceRamMb` 来）：
    // 一条也不给播。喇叭置灰比「点了必崩」诚实 —— 4 GB 机上 ASR + MT 之后
    // 已经放不下任何一台神经 TTS。
    if (!canRun('tts')) return false;
    final need = requiredForLang(lang);
    if (need.isEmpty) return false;
    return need.every((id) => _pkgs[id] == PkgStatus.done);
  }

  /// 该语种缺哪个包（弹窗要显示体积、确认后调 [startDownload] 用它）。
  ///
  /// 已就绪返回 null；语种本身不支持也返回 null —— 调用方应先看
  /// [ttsRouteFor] 再问缺包，不能把「不支持」当成「缺包」去提示下载。
  String? missingPkgForLang(String lang) {
    for (final id in requiredForLang(lang)) {
      if (_pkgs[id] != PkgStatus.done) return id;
    }
    return null;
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
    // 为 idMap 里新增的 UI 包补状态槽（现在端侧只有合包 `tts.all`）。
    // 不补的话，下面 changes 回调里的 containsKey 会直接 return，表现为
    // 「资源页点了下载，进度永远 0」。
    for (final key in idMap.keys) {
      _pkgs.putIfAbsent(key, () => PkgStatus.idle);
      _progress.putIfAbsent(key, () => 0);
    }
    // 通知文案：引擎层只管「现在在不在收字节」，话术归这里（要跟随 App 语言）。
    downloader.noticeBuilder = _downloadNotice;
    await downloader.restore();
    // 20 号问题 B：**冷启动也要对一次原生快照**。
    //
    // `reconcileNative()` 原来只挂在 `onAppResumed()`（AppLifecycleState.resumed），
    // 而冷启动不是一次 lifecycle 变化，那个回调根本不跑 —— 重启后的界面用的是
    // Dart 在后台被冻结前写下的最后一个 `receivedBytes`，真机表现就是
    // 「909 MB 的包显示 4 MB / 0%」。原生侧其实知道真实字节
    // （`bg_tasks.json` / `snapshot()`），只是没人去问。
    //
    // 顺序不能反：它内部按 `_tasks[nid]` 查任务，restore 没跑完就是空表。
    // 语义不变：只补进度、不改终态（算不算下完仍归 restore 的 allPresent 与
    // 之后的 SHA 校验）。
    await downloader.reconcileNative();
    // **再对一次**（冷启动兜底）。上面这一次跑在启动最早的阶段，原生通道偶尔
    // 还没就绪就抛 MissingPluginException，而引擎侧吞掉异常只留一行日志 ——
    // 表现就是「系统里明明还在下，界面停在杀进程那一刻的百分比」。
    // 真机实测（2026-12-12，`am force-stop` 后重开）就是这个形态，
    // 所以补一次延迟对账：幂等（只增不减），代价一次通道往返。
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 800), () async {
        if (_disposed) return;
        await downloader.reconcileNative();
        if (_disposed) return;
        // 对账只改字节数，不改状态机；这里把结果照到 UI 上，
        // 否则「其实已经下完」也得等用户点到那一页才刷新。
        for (final entry in idMap.entries) {
          final t = downloader.task(entry.value);
          if (t == null) continue;
          _applyTask(entry.key, t);
        }
        notifyListeners();
      }),
    );
    _bindDownloaderStream();
    // L2：网络一恢复就把「等待中」的任务接着下，不需要用户解锁或点任何东西。
    // iOS 跳过 —— 那边的恢复由系统后台会话 + `BgSession` 原生重投负责，装这个是空转。
    if (!isIOS) {
      NetworkWatch.install(resumeInterruptedDownloads);
    }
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

  /// 把引擎的进度流接到 UI 状态上（可重入，先取消旧订阅）。
  ///
  /// **必须抽出来单独一份**，因为清缓存（[wipeAll]）会 `cancel` 掉这条订阅 ——
  /// 当时为了防止「边删边被写回来」是对的，但清完之后再也没有人重建它：
  /// 引擎照样在下、文件照样在写，`_pkgs` 却一条事件都收不到，界面就永远停在
  /// 「0%，颗粒无收」。用户看到的「清缓存后点下载，进度永久 0%」就是这里。
  ///
  /// 于是把它做成可重复调用的：`attachDownloader` 装配时调一次，[wipeAll]
  /// 收尾时再调一次，两边共用同一段逻辑，不会再出现「取消了却没人重建」。
  void _bindDownloaderStream() {
    _dlSub?.cancel();
    final downloader = _downloader;
    if (downloader == null) {
      _dlSub = null;
      return;
    }
    _dlSub = downloader.changes.listen((t) {
      final key = _revIdMap[t.id] ?? t.id;
      if (!_pkgs.containsKey(key)) return;
      _applyTask(key, t);
      notifyListeners();
    });
  }

  /// 老版本遗留的 int8 / int8g 整包目录（方案 14 §3.3）。
  /// 资源页进页时用它决定要不要弹「模型已升级」提示。
  Future<List<Directory>> legacyMtPackDirs() =>
      LegacyMtPack.find(extraRoot: _downloader?.rootDir);

  /// 下载 int4 之前清掉旧变体目录，返回释放字节数（0 = 没有旧包）。
  Future<int> cleanupLegacyMtPack() =>
      LegacyMtPack.clear(extraRoot: _downloader?.rootDir);

  /// 前台服务通知的文案（中 / 英）。
  ///
  /// 入参是正在下载的**引擎任务 id**（如 `asr.qwen3-asr-0.6b`），所以只能按前缀
  /// 判类别，不能反查 UI 的 asr/tts/mt1 —— 那几个 id 是 UI 侧的叫法。
  /// 系统通知栏文案选英文还是中文：非中文界面都先走英文（通知不进 App 内字典）。
  bool get _noticeEn => _appLang != AppLang.zh && _appLang != AppLang.follow;

  String _downloadNotice(List<String> activeIds, int done, int total) {
    final en = _noticeEn;
    final pct = total > 0 ? ' ${(done * 100) ~/ total}%' : '';
    if (activeIds.length > 1) {
      return en
          ? 'Downloading ${activeIds.length} packages$pct'
          : '正在下载 ${activeIds.length} 个资源包$pct';
    }
    final id = activeIds.isEmpty ? '' : activeIds.first;
    final name = id.startsWith('asr')
        ? (en ? 'speech model' : '语音识别模型')
        : id.startsWith('tts')
            ? (en ? 'voice model' : '语音合成模型')
            : id.startsWith('mt')
                ? (en ? 'translation model' : '翻译模型')
                : (en ? 'resource package' : '资源包');
    return en ? 'Downloading $name$pct' : '正在下载$name$pct';
  }

  // ---------------------------------------------------------------------------
  // 通知栏：两条下载链路合成一条
  //
  // 大包（asr / tts / mt，有真实字节）和语种模型（ML Kit 黑盒）各有各的状态
  // 机，但通知栏只能有一条。谁在跑就显示谁；都在跑就说「2 项」，进度退回
  // 不确定态 —— 语种没有真实字节，硬凑一个百分比只会显得假。
  //
  // 结束时分两种收尾，区别很重要：
  //   - 全部成功 → 换成「已下载完成」留在通知栏，点击回资源页。App 内不做
  //     任何可见指示（用户定的），用户切出去就再也看不到进度，这条通知是
  //     他唯一的凭据。
  //   - 有失败 / 有暂停 → 直接撤掉。留一条「已完成」是骗人。
  // ---------------------------------------------------------------------------
  String? _pkgNoticeText;
  int _pkgDone = -1;
  int _pkgTotal = -1;
  bool _noticeShowing = false;

  /// 供 main 构造 [ModelDownloader] 时注入。
  ///
  /// 不能让引擎直接调 `DownloadForeground`：大包下完会 `stop()`，而语种还在
  /// 下 —— 通知被撤掉，用户以为全结束了。走这里合并两路状态再决定。
  DownloadNoticeSink get pkgNoticeSink => _UnifiedNoticeSink(this);

  void _pushNotice() {
    final hub = _langHub;
    final pkgActive = _pkgNoticeText != null;
    final langActive =
        hub != null && (hub.hasActive || hub.batchRunning || hub.busy);

    if (!pkgActive && !langActive) {
      if (!_noticeShowing) return;
      _noticeShowing = false;
      final failed = (hub?.sessionFailed ?? false) ||
          lastDownloadFailure != null ||
          _pkgs.values.contains(PkgStatus.paused);
      if (failed) {
        unawaited(DownloadForeground.stop());
      } else {
        unawaited(DownloadForeground.finish(_finishNoticeText()));
      }
      return;
    }

    _noticeShowing = true;
    final String text;
    var done = -1;
    var total = -1;
    if (pkgActive && langActive) {
      text = _noticeEn
          ? 'Downloading 2 items'
          : '正在下载 2 项资源';
    } else if (pkgActive) {
      text = _pkgNoticeText!;
      done = _pkgDone;
      total = _pkgTotal;
    } else {
      final h = hub!;
      text = _langNoticeText(h);
      // 语种没有字节数，进度按「已完成语种 / 总数」走。
      if (h.batchRunning) {
        done = h.batchDone;
        total = h.batchTotal;
      }
    }
    unawaited(DownloadForeground.sync(text: text, done: done, total: total));
  }

  String _finishNoticeText() =>
      _noticeEn ? 'Download complete' : '资源已下载完成';

  String _langNoticeText(LangDownloadHub hub) {
    final en = _noticeEn;
    if (hub.batchRunning) {
      return en
          ? 'Downloading language packs ${hub.batchDone}/${hub.batchTotal}'
          : '正在下载语种包 ${hub.batchDone}/${hub.batchTotal}';
    }
    final code = hub.active;
    final name = code == null ? '' : _langNameOf(code, en);
    return en ? 'Downloading $name' : '正在下载$name';
  }

  String _langNameOf(String code, bool en) {
    for (final l in Languages.available()) {
      if (l.code == code) return en ? l.en : l.zh;
    }
    return code;
  }

  /// 冷启动对账：把「已下载」从**持久化标记**拉回**磁盘事实**。
  ///
  /// 为什么必须有：`done` 是上次运行时写进磁盘的，文件却可能已经不在（用户清过
  /// 数据、系统清缓存），也可能服务端换过包、新清单多了文件（ASR 加
  /// `token_embedding.bin` 那次旧包里就没有）。不核对就会出现两个页面互相打架：
  /// 资源页读标记说「占用 917 MB、已是最新」，听译页读磁盘说「请先下载 ASR
  /// 资源包」—— 用户看到的就是「明明下过了，怎么还让我下」。
  ///
  /// 只做浅校验（存在 + 大小），不算 SHA：917 MB 全量哈希要十几秒，不能挂在
  /// 启动路径上。命中缺失 / 损坏就把包退回 idle，让「下载」按钮可点，
  /// 已落盘的完好文件保留给续传跳过；深度校验仍归用户主动点的「检查更新」。
  Future<void> reconcilePackages() async {
    final dl = _downloader;
    if (dl == null) return;
    var changed = false;
    for (final entry in _idMap.entries) {
      if (_pkgs[entry.key] != PkgStatus.done) continue;
      final integrity = await dl.verify(entry.value, deep: false);
      if (integrity != PackageIntegrity.missing &&
          integrity != PackageIntegrity.damaged) {
        continue;
      }
      _pkgs[entry.key] = PkgStatus.idle;
      _progress[entry.key] = 0;
      // 引擎侧也要退 idle：它停在 done 的话 `start()` 会直接 return，按钮点了没反应。
      dl.invalidate(entry.value);
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// 回到前台：把界面上的数字拉回真值，然后把被系统打断的下载续上。
  ///
  /// 后台期间 Dart isolate 是冻住的（iOS 直接被系统挂起），`changes` 流一条
  /// 事件都收不到，界面就停在切走那一刻。而下载其实还在跑：
  ///   * iOS —— 系统守护进程在跑后台会话，只有 `bgState` 知道真实进度；
  ///   * 安卓 —— 前台服务在跑，磁盘上的 `.part` 已经涨了。
  ///
  /// 只补进度，不判完成（那是 [reconcilePackages] 的事，要走 SHA 校验）；
  /// 收尾仍交给引擎的 `start()` —— 它重跑一遍发现文件齐了就自己置 done。
  ///
  /// 顺序不能反，三步各有各的必要性：
  ///   ① `reconcileNative` 对齐进度（拿旧百分比去算断点会错）；
  ///   ② `demoteStalled` 把「说在下、实际不动」的僵死任务归位（问题 B）——
  ///      不做这一步，③ 的 `start()` 会被「runner 还在表里」直接挡掉，
  ///      用户看到的就是「卡片写着正在下载、进度纹丝不动」；
  ///   ③ `resumeInterruptedDownloads` 自动续（网络原因中断的才算）。
  Future<void> onAppResumed({
    Duration demoteWindow = const Duration(seconds: 3),
  }) async {
    final dl = _downloader;
    if (dl == null) return;
    await dl.reconcileNative();
    await dl.demoteStalled(window: demoteWindow);
    resumeInterruptedDownloads();
  }

  /// 把「被系统打断」的下载自动续上（Q-4）。
  ///
  /// 认三种情况：
  ///   * UI 侧还停在 `downloading`：切后台那一刻还在下，回来自然该继续；
  ///   * 引擎侧 `interrupted == true`：被强杀 / 断网 / 系统回收打断留下的断点
  ///     （用户主动按暂停时引擎会把 `interrupted` 清掉，两者不会混）；
  ///   * 引擎侧 `failedOnce == true`：上一轮重试用尽归位成 paused（问题 A）。
  ///     这类包必须自动续 —— 用户的原话是「24 小时内反复断网也要下完，
  ///     打开手机就该看到它接着跑」，不是「每次断网都点一次继续」。
  ///
  /// **用户手动按的 `paused` 绝不自动续**（Q-3'）：`pausedByUser` 是唯一依据，
  /// 它只在 `start()`（点「继续」）里被清掉。替他点「继续」等于把「先别下」
  /// 当成「快下」，而且移动数据下会变成「我明明暂停了，它偷跑我流量」。
  ///
  /// 前台期间的断网恢复不归这里管：引擎自带重试链（停滞看门狗 + `maxRetries`）
  /// 会把单次抖动扛过去；重试用尽归位 paused 后，由本方法或网络回调接回来。
  void resumeInterruptedDownloads() {
    final dl = _downloader;
    if (dl == null) return;
    var changed = false;
    for (final key in _pkgs.keys.toList()) {
      final st = _pkgs[key];
      if (st == PkgStatus.done || st == null) continue;
      final task = dl.task(_taskId(key));
      if (task == null || task.state == DlState.done) continue;
      // Q-3'：用户亲手按的暂停，任何自动通道都不许拉起。
      if (task.pausedByUser) continue;
      final wasRunning = st == PkgStatus.downloading;
      final wasWaiting = st == PkgStatus.paused &&
          (task.interrupted || task.failedOnce);
      if (!wasRunning && !wasWaiting) continue;
      _pkgs[key] = PkgStatus.downloading;
      _downloadEverStarted = true;
      // 自动续上的这一轮同样要能报错：用户就在屏幕前，失败了得让他看见。
      _failureArmed = true;
      lastDownloadFailureId = null;
      lastDownloadFailure = null;
      // start() 自己幂等（真在跑就直接 return），不用先判引擎状态。
      unawaited(dl.start(_taskId(key)));
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// 由使用方（听译页）上报「这个包在磁盘上不完整」，把 UI 与引擎一起退回 idle。
  ///
  /// 场景：资源页读的是持久化标记，写着「占用 917 MB、已是最新」；听译页读的是
  /// 磁盘事实，发现缺 `token_embedding.bin`。两边各说各话，用户找不到下手的地方。
  /// 退回 idle 后资源页出现「下载」，点一次就只补缺的文件（完好的跳过）。
  void invalidatePackage(String uiId) {
    if (_pkgs[uiId] != PkgStatus.done) return;
    _pkgs[uiId] = PkgStatus.idle;
    _progress[uiId] = 0;
    _downloader?.invalidate(_taskId(uiId));
    notifyListeners();
  }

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

  /// 下载中进度条下方的「已下载 / 总量」体积（MB），对齐原型 .pkg-meta。
  ///
  /// 接了真实引擎时取任务的 receivedBytes / totalBytes（比按百分比反推更准，
  /// manifest 拉到后 totalBytes 才是真值）；一期桩模式 / golden / 测试没有引擎，
  /// 则按下面的桩值乘百分比推算。
  ///
  /// ASR 桩值取 **705 MB**：int4 档的真实下载量（decoder 356 + encoder 195
  /// + embedding 149 + 分词器 4）。旧版是 1100 MB（两个 encoder 都下），
  /// 上一版 909 MB 是纯 int8，均已过时。
  /// 真机上「已下载 / 总量」优先读任务本身的 totalBytes，这里只是拿不到任务时的兜底。
  ({int done, int total}) downloadSizeMB(String uiId) {
    const mb = 1024 * 1024;
    final t = _downloader?.task(_taskId(uiId));
    if (t != null && t.totalBytes > 0) {
      return (
        done: (t.receivedBytes / mb).round(),
        total: (t.totalBytes / mb).round(),
      );
    }
    final total = switch (uiId) {
      // ASR 换 int4：909（纯 int8）→ 705。
      'asr' => 705,
      // 语音合成已合包成 tts.all（中文 + 31 语），一次下载 430 MB。
      'tts' => 430,
      'tts.all' => 430,
      'mt1' => 470,  // 原型 mt2：Qwen3-0.6B
      _ => 705,
    };
    final pct = (_progress[uiId] ?? 0).clamp(0.0, 100.0);
    return (done: (total * pct / 100).round(), total: total);
  }

  /// 「检查更新」的真实实现：校验 index 指向的本地文件是否齐全 / 损坏。
  ///
  /// 发现缺失或损坏时把包退回 idle，用户点一次「下载」即可用断点续传补齐，
  /// 否则按钮还停在「检查更新」，唯一的自救路径变成「删除」再重下。
  /// 未接真实引擎（测试 / golden）时没有本地文件可校验，返回 unknown。
  Future<PackageIntegrity> verifyPackage(String uiId) async {
    final downloader = _downloader;
    if (downloader == null) return PackageIntegrity.unknown;
    final result = await downloader.verify(_taskId(uiId));
    if (result == PackageIntegrity.missing || result == PackageIntegrity.damaged) {
      _pkgs[uiId] = PkgStatus.idle;
      _progress[uiId] = 0;
      notifyListeners();
    }
    return result;
  }

  /// 引擎任务态 → UI 包状态（下载中 / 暂停 / 完成共用一套映射）。
  void _applyTask(String key, DlTask t) {
    // 失败不再静默回 idle：解锁状态下记录错误码并递增序号，UI 弹一次提示。
    // 引擎对多文件包可能逐文件 emit failed，用「同 id + 同错误码」去重。
    //
    // 引擎侧现在把「失败」归位成 `paused + failedOnce`（问题 A 的修法），
    // 所以判据从 `state == failed` 换成这两个字段的组合 —— 语义没变，
    // 但界面从「退回下载按钮」变成「保留进度 + 继续」。
    if (t.state == DlState.paused && t.failedOnce && _failureArmed) {
      // 没有错误码的内部失败不能冒充 'io'：'io' 会被资源页映射成「当前无网络」，
      // 于是在网络完全正常时告诉用户「无网络」。用 'internal' 落到
      // 「下载失败：未知错误」——宁可不具体，也不给错归因。
      final code = t.error ?? 'internal';
      if (lastDownloadFailureId != key || lastDownloadFailure != code) {
        lastDownloadFailureId = key;
        lastDownloadFailure = code;
        _failureSeq++;
      }
      _failureArmed = false;
    }
    _pkgs[key] = switch (t.state) {
      DlState.idle => PkgStatus.idle,
      DlState.downloading => PkgStatus.downloading,
      DlState.paused => PkgStatus.paused,
      DlState.verifying => PkgStatus.verifying,
      DlState.done => PkgStatus.done,
      // 引擎已不再产出 failed；留着这个分支只为兼容外部直接写入的旧任务。
      DlState.failed => PkgStatus.paused,
    };
    _progress[key] = t.progress * 100;
    _updateSpeed(key, t);
  }

  /// 由进度事件估算实时下载速度（字节/秒，指数平滑）。
  ///
  /// 进度的唯一来源是 `DlTask.receivedBytes`（[ModelDownloader] 每收一块就
  /// `changes` 推一次），所以速度不需要引擎再加字段：对同一任务两次事件做
  /// `Δbytes / Δt` 即可。—— 但事件可能很密（几十次/秒），小于 [_speedMinGap]
  /// 的事件先跳过，等攒够间隔再算，避免把单次抖动放大成满屏跳字。
  ///
  /// 非 downloading 态（暂停 / 校验 / 完成 / 失败）立即清空：否则暂停后还会
  /// 挂着「1.8 MB/s」，或者点继续瞬间显示上一轮的旧速度。
  static const Duration _speedMinGap = Duration(milliseconds: 500);
  void _updateSpeed(String key, DlTask t) {
    if (t.state != DlState.downloading) {
      _speedSample.remove(key);
      _speedBps.remove(key);
      return;
    }
    final now = DateTime.now();
    final prev = _speedSample[key];
    if (prev == null) {
      _speedSample[key] = (at: now, bytes: t.receivedBytes);
      return;
    }
    final us = now.difference(prev.at).inMicroseconds;
    if (us < _speedMinGap.inMicroseconds) return;
    final dt = us / Duration.microsecondsPerSecond;
    final gained = t.receivedBytes - prev.bytes;
    // Δbytes 为负（对账修正 / 任务重启）按 0 处理，速度不会倒着走。
    final instant = gained > 0 ? gained / dt : 0.0;
    final old = _speedBps[key];
    _speedBps[key] = old == null ? instant : old * 0.6 + instant * 0.4;
    _speedSample[key] = (at: now, bytes: t.receivedBytes);
  }

  /// 实时下载速度（字节/秒）。非下载态 / 尚未采到样返回 null。
  ///
  /// 超过 3 秒没有新进度事件时按 0 返回：网络断了但连接还没超时的那段窗口，
  /// 停在旧速度会误导用户以为还在下。
  double? downloadSpeedBps(String uiId) {
    // 以 UI 状态为准：它由 `_applyTask` 随引擎事件同步，暂停 / 校验 / 完成
    // 一进来就会把采样清空；不直接读 task 是为了桩模式与单测也能独立驱动。
    if (_pkgs[uiId] != PkgStatus.downloading) return null;
    final bps = _speedBps[uiId];
    if (bps == null) return null;
    final sample = _speedSample[uiId];
    if (sample != null &&
        DateTime.now().difference(sample.at) > const Duration(seconds: 3)) {
      return 0;
    }
    return bps;
  }

  /// 实时下载速度文案（`1.2 MB/s` / `320 KB/s`）；不显示时返回 null。
  String? downloadSpeedText(String uiId) {
    final bps = downloadSpeedBps(uiId);
    return bps == null ? null : formatSpeedText(bps);
  }

  /// 字节/秒 → 网速文案。独立成静态方法便于单测，也避免 UI 各处各写一套。
  static String formatSpeedText(double bytesPerSecond) {
    const kb = 1024.0;
    const mb = 1024.0 * 1024.0;
    if (bytesPerSecond >= mb) {
      return '${(bytesPerSecond / mb).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= kb) {
      return '${(bytesPerSecond / kb).round()} KB/s';
    }
    return '${bytesPerSecond.round().clamp(0, 1023)} B/s';
  }

  /// 测试专用：把一条引擎任务快照手工送进状态机（不经过流），
  /// 用来驱动 [_updateSpeed] 的时间采样。
  @visibleForTesting
  void debugApplyDownloadTask(String uiId, DlTask t) {
    _applyTask(uiId, t);
    notifyListeners();
  }

  /// UI id → 引擎任务 id（未映射时同名）。
  String _taskId(String uiId) => _idMap[uiId] ?? uiId;

  /// 是否有外设连着。三个来源取「或」：
  /// - `kPromoShots`：商店图要显示已连接态
  /// - `_deviceConnected`：测试 / 演示直接置位（`connectDevice()`、`prepareReady()`）
  /// - `bt.connected`：真实系统状态（W10）
  bool get deviceConnected =>
      kPromoShots || _deviceConnected || (_device?.connected ?? false);

  /// 已连接设备名 / MAC / 电量，未连接返回 null / -1。
  String? get deviceName => _device?.deviceName;
  String? get deviceMac => _device?.deviceMac;
  int get deviceBattery => _device?.battery ?? -1;

  /// 跳系统蓝牙设置。App 内不再维护自己的蓝牙页：配对、重连、改名字都是系统的
  /// 事，抄一份只会跟着各 ROM 的差异打架，而且 A2DP/HEADSET 的 connect() 是
  /// @hide，本来就调不到。
  ///
  /// 跳之前先要 BLUETOOTH_CONNECT：没这个权限，原生侧连「当前有没有设备连着」
  /// 都回答不了，用户在系统页连完耳机回来，首页只会继续显示「添加设备」。
  /// 用户拒绝也照样跳（系统层还能连），只是回来多半还是读不到状态。
  Future<bool> openBluetoothSettings({
    Duration permissionTimeout = const Duration(seconds: 8),
  }) async {
    final dev = _device;
    // 宿主没接设备端口（客户 App / 桌面）就没什么可跳的：直接返回 false，
    // 让 UI 走「此设备不支持外设」的兜底，而不是打开一个不相关的设置页。
    if (dev == null) return false;
    await dev.ensurePermission(timeout: permissionTimeout);
    return dev.openSettings();
  }

  /// 必装资源包是否全部就绪（不含 MT —— MT 是三选一的引擎选择）。
  ///
  /// iOS 不计 tts：系统发音人用不上神经包、资源页也不显示那张卡（Q6），
  /// 若把 tts 算进来，iOS 上永远等不到「全部下载完成」提示。
  bool get resourcesReady =>
      packagesReady(isIOS ? requiredPkgIds.where((id) => id != 'tts').toSet() : requiredPkgIds);

  /// 指定资源包是否全部就绪（资源门控按屏取子集，见 AppNav.resNeeds）。
  ///
  /// 不在状态表里的包视为「该功能不依赖它」：例如文字翻译依赖的是翻译引擎，
  /// 不是 asr / tts 包。引擎是否可用由页面在用的时候探测并提示，
  /// 不能在这里按「全部包 done」卡死——否则无 GMS 机型会永久进不去。
  bool packagesReady(Set<String> ids) => kPromoShots ||
      ids.every((id) => _pkgs[id] == null || _pkgs[id] == PkgStatus.done);

  /// 是否有「正在跑」的下载（含暂停）。
  ///
  /// 用途：判断整批下载是否收尾（`_allDonePending`）。暂停算「没跑完」，
  /// 所以这里必须带上 paused，否则一暂停就会误弹「全部下载完成」。
  bool get downloadInProgress =>
      _pkgs.values.any((s) => s == PkgStatus.downloading || s == PkgStatus.paused);

  /// 是否有下载在真的收字节（**不含暂停**）。
  ///
  /// 注意：资源页的离页拦截已经删掉了 —— 用户明确要求「返回可以返回，下载在
  /// 后台继续」。这个 getter 仍然保留，因为它同时是通知栏文案与测试的判据。
  bool get hasActiveDownload => hasCoreDownload || langHub.hasActive;

  /// 只有大包（ASR / TTS / MT 整包）在真在下载，不含语种。
  ///
  /// 语种进度靠整机接收流量估算，若此刻还有大包在收字节，流量会串号、
  /// 两个进度互相虚高，所以估算前必须先问这一句。
  bool get hasCoreDownload => _pkgs.values.any((s) => s == PkgStatus.downloading);

  // ---------------------------------------------------------------------------
  // 语种模型下载（ML Kit 一语种一模型，共 59 个）
  //
  // 队列原来长在资源页的 State 里，页面一销毁就跟着没了：当前那个语种还会
  // 下完（GMS 在自己进程里跑），但后面排队的永远不会开始。用户要「返回了、
  // 退后台了也能继续下」，队列就必须挂在比页面活得久的地方 —— 也就是这里。
  //
  // 页面退化成纯展示：读状态、订阅事件弹 toast，不再持有任何下载逻辑。
  // ---------------------------------------------------------------------------
  LangDownloadHub? _langHub;

  /// 测试注入的引擎（`ensureLangHub`）。非 null 时优先于真实引擎 ——
  /// 单测要的是「页面到底调了谁」，不是真的去建 542 MB 的会话。
  TranslatorEngine? _engine;

  Qwen3TranslatorEngine? _qwen3Engine;

  /// 兼容既有类型引用；2026-12-10 起只有 qwen3，旧存档的 `mlkit` 在恢复时映射过来。
  MtEngine _mtEngine = MtEngine.qwen3;

  /// 整包不可用原因（`pack` 未下载 / `broken` 包损坏），供 UI 弹一次说明。
  String? _mtFallbackReason;
  String? get mtFallbackReason => _mtFallbackReason;

  /// 当前引擎（恒为 Qwen3，保留 getter 兼容既有引用）。
  MtEngine get selectedMtEngine => _mtEngine;

  /// 语种下载协调器（懒创建，全 App 单实例）。
  LangDownloadHub get langHub => _langHub ??= _createLangHub();

  /// 当前引擎实例（四个翻译页统一从这里取）。
  /// Qwen3 是百 MB 级常驻，反复 new 会直接 OOM，所以全局缓存一份。
  TranslatorEngine get translatorEngine => _engine ?? qwen3Engine;

  /// 兼容旧签名：传任何值都返回唯一的 Qwen3。
  TranslatorEngine engineOf(MtEngine e) => qwen3Engine;

  /// Qwen3 引擎（预热 / 资源页要用它查加载状态）。
  Qwen3TranslatorEngine get qwen3Engine => _qwen3Engine ??= Qwen3TranslatorEngine();

  /// 语音两页（同传听译 / 面对面）的翻译引擎 —— 同为 Qwen3。
  ///
  /// 语种仍被 ASR 锁在 28 种（见 [languagesFor]）。ASR（约 1.05 GB）与
  /// Qwen3 MT（int4 约 542 MB）在语音页同时驻留，这是当前既定策略；
  /// 离开语音页 12 秒后由 [_onVoiceUiIdle] 收回 ASR。
  TranslatorEngine get voiceTranslatorEngine => translatorEngine;

  /// 把 Qwen3 常驻的百 MB 级会话还给系统（可重建，代价是下次重新加载）。
  /// 调用点：资源页删除整包 / 进程结束时；不再有「切回 ML Kit」这种场景。
  Future<void> releaseQwen3() async {
    final e = _qwen3Engine;
    if (e == null) return;
    _qwen3Engine = null;
    await e.dispose();
  }

  /// 单引擎就绪判定：**不再有引擎间兜底**。
  ///
  /// 闸 1 包就绪 → 闸 2 通道可用；任一不过就返回不可用原因，
  /// 由 UI 引导去资源页下载，而不是偷偷换一个引擎。
  Future<MtEngine> resolveMtEngine() async {
    _mtFallbackReason = null;
    if (status('mt1') != PkgStatus.done) {
      _mtFallbackReason = 'pack';
      return MtEngine.qwen3;
    }
    if (!await qwen3Engine.isAvailable()) {
      _mtFallbackReason = 'broken';
      return MtEngine.qwen3;
    }
    return MtEngine.qwen3;
  }

  /// 某屏可选语种（唯一入口，四个页面不再各自拼列表）。
  ///
  /// - 语音两页（听译 / 面对面）：恒 28 种，受 ASR 能力硬约束；
  /// - 拍照：Qwen3 119 ∩ OCR 可识别，约 80 种，避免选了却拍不出字；
  /// - 文字：Qwen3 全量 119 种。
  List<Language> languagesFor(String route, {required bool isSource}) {
    if (_voiceRoutes.contains(route)) return Languages.voiceAvailable();
    if (route == '/s-camera') return Languages.cameraAvailable();
    return Languages.forEngine(MtEngineId.qwen3);
  }

  /// 页面进来时调一次：把测试注入的引擎绑定到 hub 上。
  ///
  /// 只在 hub 还没创建时生效 —— hub 创建后再换引擎会让「状态在 A 引擎、
  /// 下载跑在 B 引擎」，两边的已下载清单对不上。
  LangDownloadHub ensureLangHub([TranslatorEngine? engine]) {
    if (engine != null && _langHub == null) _engine = engine;
    return langHub;
  }

  LangDownloadHub _createLangHub() {
    final hub = LangDownloadHub(
      // 真实 App 已没有「按语种下载」入口（Qwen3 是整包），这里只保留
      // 测试注入能力；未注入时传唯一引擎，downloadModel 会如实返回 unsupported。
      engine: _engine ?? qwen3Engine,
      coreDownloading: () => hasCoreDownload,
    );
    // 用 addListener 而不是 `onChanged =`：资源页也要监听同一个 hub（重绘），
    // 单槽会被它顶掉 —— 语种在后台下时通知栏就不再更新了。
    hub.addListener(() {
      _pushNotice();
      notifyListeners();
    });
    return hub;
  }

  /// 语种自动重试队列（转发给 hub，早期调用点保持不变）。
  LangRetryQueue get langRetry => langHub.retry;
  bool get enteredResViaGate => _enteredResViaGate;
  /// 是否已同意当前版本的《用户协议》《隐私政策》。
  bool get consentGranted => _consentVersion == AppLinks.consentVersion;

  /// 记录本次同意（含版本号，升级协议后会自动要求重新同意）。
  Future<void> acceptConsent() async {
    _consentVersion = AppLinks.consentVersion;
    await _store?.write(_kConsent, AppLinks.consentVersion);
    notifyListeners();
  }

  ThemeMode get themeMode => _themeMode;
  AppLang get appLang => _appLang;
  List<HistoryEntry> get history => List.unmodifiable(_history);
  HistoryEntry? _selectedHistory;
  HistoryEntry? get selectedHistory => _selectedHistory;
  void selectHistory(HistoryEntry entry) {
    _selectedHistory = entry;
    notifyListeners();
  }

  String get cacheSize => AppWipe.formatBytes(_dataBytes);

  /// 由「我的」页测完真实占用后写回（测量要 IO，不放在 getter 里）。
  void setDataBytes(int bytes) {
    if (_dataBytes == bytes) return;
    _dataBytes = bytes;
    notifyListeners();
  }

  /// 当前跟踪的资源包 UI id（顺序即资源页展示顺序）。
  ///
  /// 给 `diagnostics()` 用：诊断要把「每个包什么状态」报出来，硬编码 id 列表
  /// 在加包时会静默漏掉一项。
  List<String> get pkgIds => List<String>.unmodifiable(_pkgs.keys);

  PkgStatus status(String id) => _pkgs[id] ?? PkgStatus.idle;
  /// 下载进度百分比（0..100）。
  ///
  /// **优先读引擎任务的实时值**。`_progress` 只是流事件的缓存：某次事件没
  /// 送到（页面重建 / 订阅切换的窗口期），UI 就会永远停在旧数字上 —— 真机上
  /// 出现过「已下载 17 MB / 1.1 GB，右侧却写 0%」。引擎里的 `receivedBytes`
  /// 才是真值，而且同一张卡片上的体积文案（[downloadSizeMB]）本来就是直读
  /// 它的；两处必须同源，否则体积在涨、百分比不动，看着就像卡死。
  double progress(String id) {
    final t = _downloader?.task(_taskId(id));
    if (t != null && t.totalBytes > 0) {
      return (t.progress * 100).clamp(0.0, 100.0);
    }
    return _progress[id] ?? 0;
  }

  /// 语种撞车时的兜底语言。
  ///
  /// 用户把源语言选成和译文一样时，**不阻断、不弹提示**，而是静默把「刚被
  /// 用户改动的那一侧之外」换成默认语言：改源 → 目标给 English；改目标 →
  /// 源给中文。这两个是产品里最常用的组合，也一定在各屏支持的语种表内。
  static const String _fbEn = 'en';
  static const String _fbZh = 'zh';

  /// 语音场景的两屏：只认 [Languages.voiceCodes] 里的 28 种。
  /// 用路由字符串而不是 AppRoutes 常量 —— router 反向依赖各页面，导入会成环。
  static const Set<String> _voiceRoutes = {'/s-listen', '/s-face'};

  /// 四个翻译屏：界面语言变化时要联动它们的源语言。
  static const Set<String> _translateRoutes = {'/s-listen', '/s-face', '/s-camera', '/s-text'};

  /// 取一个不等于 [avoid] 的兜底语种。
  String _fallbackOther(String avoid) =>
      avoid.toLowerCase() == _fbEn ? _fbZh : _fbEn;

  /// 归一到主语言码：历史存档出现过 `zh-CN` / `zh-Hans` 这类带地区的写法。
  static String _primaryCode(String code) {
    final c = code.trim().toLowerCase();
    return c.contains('-') ? c.split('-').first : c;
  }

  /// 各屏语种对。
  ///
  /// 存档里可能残留「源 = 目标」的历史脏数据（旧版本允许这么存下来），这里
  /// 读取时顺手在内存中纠正，免得入口处再弹「原文和译文语言不能相同」。
  /// 不在这里落盘 —— 这是 getter，build 期间会被反复调用，写盘只会添乱；
  /// 真正落盘交给 [setLang]。
  (String src, String tgt) langPair(String route) {
    var p = _langPairs[route] ?? (_fbZh, _fbEn);
    var changed = false;
    // 语音场景只留 28 种：老存档可能有表外语种（如 bg/uk/th 之外那批），
    // 选择器里根本不存在，会变成「选不中 + 静默不识别」。读到就纠正到默认值。
    if (_voiceRoutes.contains(route)) {
      if (!Languages.voiceCodes.contains(_primaryCode(p.$1))) {
        p = (_fbZh, p.$2);
        changed = true;
      }
      if (!Languages.voiceCodes.contains(_primaryCode(p.$2))) {
        p = (p.$1, _fbEn);
        changed = true;
      }
    } else {
      // 文字 / 拍照：语种表随引擎变（59 / 119）。存档里可能留着上一个引擎
      // 才有的语种（`yue` 之于 ML Kit、`eo` 之于 Qwen3），读到就按同一套
      // 三级规则纠正，否则选择器会「选不中当前项」。
      final engine = _mtEngine.id;
      final ms = Languages.mapForEngine(p.$1, engine);
      if (ms == null) {
        p = (_fbZh, p.$2);
        changed = true;
      } else if (ms != p.$1) {
        p = (ms, p.$2);
        changed = true;
      }
      final mt = Languages.mapForEngine(p.$2, engine);
      if (mt == null) {
        p = (p.$1, _fbEn);
        changed = true;
      } else if (mt != p.$2) {
        p = (p.$1, mt);
        changed = true;
      }
    }
    if (p.$1.toLowerCase() != p.$2.toLowerCase()) {
      if (changed) _langPairs[route] = p;
      return p;
    }
    final fixed = (p.$1, _fallbackOther(p.$1));
    _langPairs[route] = fixed;
    return fixed;
  }

  /// 写入某屏的语种对。
  ///
  /// 撞车时自动修正另一侧：改源语言 → 目标换成默认；改目标语言 → 源换成默认。
  /// 四个翻译页（文字 / 拍照 / 听译 / 面对面）共用这一处逻辑，页面里不再各自
  /// 拦一道 toast。
  void setLang(String route, {String? src, String? tgt}) {
    final cur = langPair(route);
    var nextSrc = src ?? cur.$1;
    var nextTgt = tgt ?? cur.$2;
    if (nextSrc.toLowerCase() == nextTgt.toLowerCase()) {
      if (src != null) {
        nextTgt = _fallbackOther(nextSrc);
      } else {
        nextSrc = _fallbackOther(nextTgt);
      }
    }
    _langPairs[route] = (nextSrc, nextTgt);
    _saveLangPairs();
    notifyListeners();
  }

  /// 源 / 目标对调。语种栏中间那枚箭头（单向 → 和双向 ⇄ 都算）走这里，
  /// 四个翻译页共用，避免各写一遍。
  ///
  /// 走 [setLang] 而不是直接写 `_langPairs`：两边相同的脏数据要按同一口径纠正，
  /// 也要落盘 + 通知。
  void swapLangs(String route) {
    final cur = langPair(route);
    setLang(route, src: cur.$2, tgt: cur.$1);
  }

  /// 测试辅助 / 演示用：直接置为已连接。
  ///
  /// 真实链路已经改由 [bt] 驱动（W10），这里保留是为了让门控类单测不必去装
  /// 原生蓝牙通道。生产代码不再调用它。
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

  /// 界面语言变了 → 四个翻译屏的**源语言**改成新界面语言（撞车时翻成另一种）。
  ///
  /// 只在宿主 locale **真的变化**时调用（见 `KunjingAiTranslateKit.wrap` 里的
  /// `_LocaleSync`），启动时不跑 —— 那会把手动选的语种对覆盖掉。
  ///
  /// 语义：界面是英文，打开翻译页默认就是「英语 → 中文」，用户不用每屏再选一次。
  void syncDefaultLangPair(String uiLangCode) {
    final want = _primaryCode(uiLangCode);
    // 表外语种不动：界面语言是 es 而翻译表里没有 es 时，硬设会让四屏都「选不中」。
    if (!Languages.fallback.any((l) => l.code == want)) return;
    var changed = false;
    for (final route in _translateRoutes) {
      // 语音两屏只认 28 种：目标语言不在池里就整屏跳过，别写脏数据。
      if (_voiceRoutes.contains(route) && !Languages.voiceCodes.contains(want)) continue;
      final cur = _langPairs[route] ?? (_fbZh, _fbEn);
      final tgt = _primaryCode(cur.$2) == want ? _fallbackOther(want) : cur.$2;
      if (_primaryCode(cur.$1) == want && cur.$2 == tgt) continue;
      _langPairs[route] = (want, tgt);
      changed = true;
    }
    if (!changed) return;
    _saveLangPairs();
    notifyListeners();
  }

  void markEnteredResViaGate() => _enteredResViaGate = true;
  void clearEnteredResViaGate() => _enteredResViaGate = false;

  /// iOS 走系统发音人（AVSpeechSynthesizer），神经 TTS 包用不上、资源页也不显示
  /// （15 号文档 Q6）。判定统一走 KunjingAiPlatform.isIOS（可测试注入）。
  bool get isIOS => KunjingAiPlatform.isIOS;

  /// 测试专用：直接把某个包推到指定状态，用于精确构造门控场景
  /// （门控依赖「哪个包缺、MT 处于 idle/dl/paused 哪态」，公开 API 只能粗粒度模拟）。
  @visibleForTesting
  void setPkgStatusForTest(String id, PkgStatus status, {int? progress}) {
    _pkgs[id] = status;
    _progress[id] = progress?.toDouble() ?? (status == PkgStatus.done ? 100.0 : 0.0);
    notifyListeners();
  }

  /// 开始下载。返回 false 表示被拦下：`lastDownloadBlock` 说明原因
  /// （`ram` 机型档位不足 / `source` 该包没有配置下载源，如仓库仍是占位符）。
  ///
  /// [force] 跳过机型档位检查 —— **只给隐藏自检页用**，不是产品功能。
  /// 存在的理由：iOS 侧要在 iPhone XR（3 GB，上报约 2.9 GB）上验证 ASR 到底会不会
  /// 被 jetsam 杀掉（F2 熔断判据），而 `asr` 包门槛写的是 4500 MB，正常路径连
  /// 下载都不让开始。不放行就永远拿不到「XR 上到底跑不跑得动」的真实数据 ——
  /// 「不能试」和「试过不行」是两件事，前者没有信息量。
  ///
  /// 风险由调用方承担：强制下载只突破下载门槛，加载时该 OOM 还是 OOM。
  bool startDownload(String id, {bool force = false}) {
    if (!_pkgs.containsKey(id) || _pkgs[id] == PkgStatus.done) return true;
    // 已经在下了：重复调用不能把进度清零，否则用户看到的就是「越点越少」。
    if (_pkgs[id] == PkgStatus.downloading) return true;
    if (!force && !canRun(id)) {
      lastDownloadBlock = 'ram';
      notifyListeners();
      return false;
    }
    // 真实引擎已接但该包没有任务定义（index 仍是 PENDING_ 占位 / 尚未下架条目）：
    // 保持 idle 并明确告知，而不是让 UI 卡在一个永远不动的假进度条上。
    if (_downloader != null && _downloader!.task(_taskId(id)) == null) {
      _pkgs[id] = PkgStatus.idle;
      _progress[id] = 0;
      lastDownloadBlock = 'source';
      notifyListeners();
      return false;
    }
    lastDownloadBlock = null;
    _pkgs[id] = PkgStatus.downloading;
    _progress[id] = 0;
    _downloadEverStarted = true;
    // 二期：有真实引擎则交给引擎；否则退回模拟进度（一期回归 / 测试）。
    if (_downloader != null) {
      // 这次是用户主动发起的下载：解锁一次失败提示（中途断网要让用户知道）。
      // 同时清空上一次的错误指纹，否则同 id 同错误码的「重试后又失败」
      // 会被下面的去重误判成同一事件，用户看不到第二次提示。
      _failureArmed = true;
      lastDownloadFailureId = null;
      lastDownloadFailure = null;
      _downloader!.start(_taskId(id));
    } else {
      _ensureTicker();
    }
    notifyListeners();
    return true;
  }

  /// 把「该下但没在下」的包全部推起来。
  ///
  /// **暂停的必须一并续上**（曾经只认 idle，漏了 paused）：用户在资源页点了
  /// 「暂停」→ 回首页点同传 → 门控弹「离线资源未下载」→ 点「去下载」→
  /// 走到这里。若只处理 idle，暂停中的包被跳过、已完成的包也跳过，结果**一个
  /// 包都没动**，用户落在资源页看着 25% 的进度条和「继续」按钮，以为按钮坏了。
  /// 「去下载」的语义是「我要它继续下」，不是「只下还没开始下的」。
  ///
  /// downloading 不重复启动（[startDownload] 也拦着）；done 无需再动。
  ///
  /// [only] 是门控传进来的「**这一页到底缺哪几个包**」。不传时退回必装两包
  /// （首页 / 资源页「全部下载」的语义）。
  ///
  /// 为什么必须能指定：`AppNav.resNeeds` 里文字翻译要的是 `{mt1, tts}`、拍照只要
  /// `{mt1}`，而这里原来写死 `requiredPkgIds = {asr, tts}` —— 用户从文字翻译页被
  /// 门控拦下，点「去资源包」，结果下去下一堆**这一页根本不需要的 ASR**，真正
  /// 要的 mt1 一个字节都没动，回来还是进不去。这就是「门控去资源包下错包」。
  void batchDownload({Set<String>? only}) {
    final ids = only ?? requiredPkgIds;
    for (final id in ids) {
      // iOS 跳过 tts：系统发音人不需要神经包（Q6），资源页也不显示那张卡，
      // 若照下会产生一个用户永远看不到、也无法在界面控制的隐藏下载任务。
      if (id == 'tts' && isIOS) continue;
      switch (_pkgs[id]) {
        case PkgStatus.idle:
          startDownload(id);
        case PkgStatus.paused:
          resume(id);
        case PkgStatus.downloading:
        case PkgStatus.verifying: // 收尾校验中不重复发起下载
        case PkgStatus.done:
        case null:
          break;
      }
    }
  }

  void pause(String id) {
    if (_pkgs[id] != PkgStatus.downloading) return;
    _pkgs[id] = PkgStatus.paused;
    _downloader?.pause(_taskId(id));
    notifyListeners();
  }

  /// 这个包上次是被强杀 / 崩溃打断的（而不是用户自己按的暂停）。
  ///
  /// 只用来换文案：两种情况都能续传，但「上次被杀」不主动点一下永远不会动，
  /// 得催；「已暂停」是用户自己按的，不该再催他。
  bool interrupted(String uiId) {
    final t = _downloader?.task(_taskId(uiId));
    return t != null && t.interrupted;
  }

  /// 这个包上一轮是**因错误归位**的（断网 / 校验失败 / 源不可用）。
  ///
  /// 卡片据此说「网络不稳定，已下 X%，请继续下载」而不是「已暂停」——
  /// 用户需要知道刚才发生了什么，否则「怎么突然停了」会变成新的困惑。
  bool failedOnce(String uiId) {
    final t = _downloader?.task(_taskId(uiId));
    return t != null && t.failedOnce;
  }

  /// 这个包是**用户亲手按的暂停**（只有点「继续」才会继续）。
  bool pausedByUser(String uiId) {
    final t = _downloader?.task(_taskId(uiId));
    return t != null && t.pausedByUser;
  }

  /// 上一次归位时的错误码（没有就空串）。
  ///
  /// 卡片文案要用它分辨「网络不稳」和「写盘失败」这类**非网络**归位：
  /// 只靠 `failedOnce` 无法区分，一律说成网络问题会把用户引去开关飞行模式。
  String lastError(String uiId) {
    final t = _downloader?.task(_taskId(uiId));
    return t?.error ?? '';
  }

  void resume(String id) {
    if (_pkgs[id] != PkgStatus.paused) return;
    _pkgs[id] = PkgStatus.downloading;
    if (_downloader != null && _downloader!.task(_taskId(id)) != null) {
      _failureArmed = true;
      lastDownloadFailureId = null;
      lastDownloadFailure = null;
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

  /// 清空全部翻译历史，含拍照记录落盘的原图与译文图，保留资源包与偏好。
  ///
  /// 客户 App 的「清空记录」走这里。**不合并成「一键清空数据」**：删 450 MB
  /// 模型没问题，但用户得重下半小时 —— 两个诉求不该共用一个按钮。
  Future<void> clearHistory() async {
    if (_history.isEmpty) return;
    final dropped = List<HistoryEntry>.from(_history);
    _history.clear();
    _selectedHistory = null;
    _saveHistory();
    notifyListeners();
    for (final entry in dropped) {
      await _deleteShotFiles(entry);
    }
  }

  /// 清空全部离线资源包（ASR / TTS / 翻译模型），保留历史与偏好。
  ///
  /// 与 [removePackage] 的区别：这个会**等文件真的删完**才返回，客户调完就能
  /// 把「资源占用」显示成 0；那个是给资源页单条删除用的，不阻塞 UI。
  Future<void> clearResources() async {
    final dl = _downloader;
    final ids = _pkgs.keys.toList();
    // 先全部取消并置回 idle：否则边删边被写回来等于没清。
    for (final id in ids) {
      try {
        dl?.cancel(_taskId(id));
      } catch (_) {}
      _pkgs[id] = PkgStatus.idle;
      _progress[id] = 0;
    }
    _enteredResViaGate = false;
    _downloadEverStarted = false;
    notifyListeners();
    if (dl == null) return;
    for (final id in ids) {
      try {
        await dl.remove(_taskId(id));
      } catch (_) {
        // 单个包删不掉（ONNX 会话 mmap 持有）不让整个清理失败。
      }
    }
    notifyListeners();
  }

  /// 是否该弹「全部下载完成」。
  ///
  /// 除了必装包就绪之外，**MT 也必须 done**：`resourcesReady` 只看 `{asr, tts}`
  /// （MT 是引擎选择，不在必装集合里），于是「只下了 ASR + TTS」那一刻它就为真，
  /// `downloadInProgress` 也已经是 false（mt1 停在 idle，既不是 downloading 也不是
  /// paused）→ 用户从门控进来、刚下完两个包，就被弹一句「全部下载完成」，而翻译
  /// 模型一个字节都没有，回去文字翻译照样进不去。
  ///
  /// 只在这里加条件，`resourcesReady` **不动**：它还被门控 / 卡片状态复用，
  /// 改它会连带把「资源就绪」判成 false，牵连面比这个大得多。
  bool get shouldShowAllDone =>
      _downloadEverStarted &&
      !downloadInProgress &&
      resourcesReady &&
      _pkgs['mt1'] == PkgStatus.done &&
      _enteredResViaGate;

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
      // 丢条目必须连图一起丢：拍照记录的两张图存在磁盘上，只删条目的话
      // 「历史只有 200 条」，shots/ 目录却能涨到几百 MB。
      final dropped = _history.sublist(maxHistoryEntries);
      _history.removeRange(maxHistoryEntries, _history.length);
      for (final d in dropped) {
        unawaited(_deleteShotFiles(d));
      }
    }
    _saveHistory();
    notifyListeners();
  }

  /// 删除一条翻译记录，返回被删的那条（key 不存在时返回 null）。
  ///
  /// 幂等：重复点删除只会第一次生效，不会抛。选中态若正是这条，一并清空
  /// —— 否则详情页删完再读 [selectedHistory] 会拿到已删记录。
  HistoryEntry? removeHistory(String key) {
    final i = _history.indexWhere((h) => h.key == key);
    if (i < 0) return null;
    final removed = _history.removeAt(i);
    if (_selectedHistory?.key == key) _selectedHistory = null;
    _saveHistory();
    unawaited(_deleteShotFiles(removed));
    notifyListeners();
    return removed;
  }

  /// 删掉拍照记录落盘的两张图（原图 + 译文图）。
  ///
  /// 不 await：删除记录是同步感知的操作，用户不该等文件 IO。失败也静默 ——
  /// 文件可能已被系统清理、或被相册缓存占着，删不掉不该让「删记录」失败。
  static Future<void> _deleteShotFiles(HistoryEntry e) async {
    for (final path in [e.imagePath, e.renderedPath]) {
      if (path == null || path.isEmpty) continue;
      try {
        final f = File(path);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  /// 清除全部数据后的**内存与偏好**重置。
  ///
  /// 文件那部分由 [AppWipe.wipeFiles] 负责（要 path_provider，本类不直接依赖）。
  /// 两者合起来才等价于「重新装了一个 APK」：
  /// - 偏好键全删：主题、界面语言、各屏语种、历史、协议同意版本
  /// - 资源包状态回到 idle：否则重启前 UI 还显示「已下载 917 MB」，点进去却报缺文件
  /// - 同意版本置空：下次启动重新弹同意页
  Future<void> wipeAll() async {
    // 先停下载：边删文件边被写回来，等于没清。
    for (final id in _pkgs.keys.toList()) {
      try {
        _downloader?.cancel(_taskId(id));
      } catch (_) {}
    }
    await _dlSub?.cancel();
    _dlSub = null;
    _ticker?.cancel();
    _ticker = null;

    try {
      await _store?.clear();
    } catch (_) {
      // 偏好清不掉也不该让整个流程失败，内存里照样重置。
    }

    _consentVersion = null;
    _history.clear();
    _langPairs.clear();
    _themeMode = ThemeMode.light;
    _appLang = AppLang.follow;
    for (final id in _pkgs.keys.toList()) {
      _pkgs[id] = PkgStatus.idle;
      _progress[id] = 0;
    }
    _dataBytes = 0;
    _enteredResViaGate = false;
    _downloadEverStarted = false;
    // 收尾必须把进度订阅接回来：上面为「边删边写」取消过一次，但清完之后
    // 引擎还是那个引擎，用户马上再点下载，没有订阅就一条进度事件都收不到。
    // （问题 A：清缓存后点下载，进度永久 0%。）
    _bindDownloaderStream();
    notifyListeners();
  }

  /// 测试辅助：一键置为「已连接 + 资源就绪」，跳过门控。
  void prepareReady() {
    _deviceConnected = true;
    // 全部资源就绪：asr / tts + MT 整包。
    // 2026-12-10 起 MT 是四页翻译的唯一引擎，也是资源门控的必需依赖（15 号文档），
    // prepareReady 的语义是「两道门控都过、四页都能进」，若 MT 仍 idle 则文字/拍照
    // 会被新门控拦下，与这个方法名的承诺不符。iOS 的 tts 包虽然用不上，置 done 也无害。
    for (final id in {...requiredPkgIds, 'mt1'}) {
      _pkgs[id] = PkgStatus.done;
      _progress[id] = 100;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _voiceIdleTimer?.cancel();
    _dlSub?.cancel();
    // 屏幕常亮计数归零（问题 F）：宿主「退出离线翻译」可能整段 pop 掉，
    // 某些页面的 dispose 根本不会跑，计数就会一直 > 0 —— 用户的屏幕再也不会
    // 自动息屏，而且完全看不出是我们干的。
    unawaited(ScreenAwake.reset());
    // 语种下载队列（含自动重试）必须在这里收：它还持有 Timer 和引擎回调，
    // 留着只会在树拆掉之后继续朝已经不存在的 UI 发通知。
    _langHub?.dispose();
    _device?.removeListener(_onDeviceChanged);
    // 收掉下载保活通知。Dart 侧没了就没人更新进度，留着会变成一条永远 3% 的
    // 假通知；用户主动划掉 App 等同于放弃这轮下载，由原生 onTaskRemoved 兜底。
    unawaited(DownloadForeground.stop());
    // 引擎是进程级单例（Qwen3 常驻 768 MB）：AppState 销毁时要关掉会话，
    // 否则重进 App（热重启 / 测试多次建 state）会叠着两个 768 MB。
    unawaited(_qwen3Engine?.dispose() ?? Future<void>.value());
    _disposed = true;
    super.dispose();
  }

  /// 已经 `dispose()`。
  ///
  /// 延迟回调（冷启动补对账那 800 ms）可能落在销毁之后：测试里每次 `pumpWidget`
  /// 都建一个 AppState，上一份被销毁时那个 Future 还在飞 —— 直接 `notifyListeners()`
  /// 会抛 `A AppState was used after being disposed`。生产上重建引擎同理。
  bool _disposed = false;
}

/// 大包下载的通知出口：把状态交给 [AppState] 合并，而不是自己直接推通知。
///
/// 直接推会有一个很明显的错：大包下完调 `stop()`，而语种还在下 —— 通知被
/// 撤掉，用户以为全都结束了。这里只更新「大包这一路」的状态，由 AppState
/// 看两路合起来该显示什么。
class _UnifiedNoticeSink implements DownloadNoticeSink {
  _UnifiedNoticeSink(this._owner);

  final AppState _owner;

  @override
  Future<void> sync({required String text, int done = -1, int total = -1}) async {
    _owner._pkgNoticeText = text;
    _owner._pkgDone = done;
    _owner._pkgTotal = total;
    _owner._pushNotice();
  }

  @override
  Future<void> stop() async {
    _owner._pkgNoticeText = null;
    _owner._pkgDone = -1;
    _owner._pkgTotal = -1;
    _owner._pushNotice();
  }
}

/// 状态注入作用域：全屏共享一份 AppState。
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
      : super(notifier: state);

  /// 取当前状态。
  ///
  /// 两级回落，顺序不能反：
  ///   1. 树上的 [AppScope]（宿主套了 `KunjingAiTranslateKit.wrap`，或自己套了
  ///      这个 widget）——走 `dependOnInheritedWidgetOfExactType`，状态变了自己重建；
  ///   2. 全局 [KunjingAiRuntime.state]（`initialize()` 装配的那个）——**不建立依赖**，
  ///      页面不会因为状态变化自动重画。
  ///
  /// 第 2 级是为了**不崩**：以前这里是 `assert(scope != null)` 再 `scope!.notifier!`，
  /// debug 下断言拦得住，release 下 null 断言直接崩。客户只要漏套一层 scope，
  /// 点进任何一页就是闪退 —— 这种崩法我们没设备根本测不出来，只能从代码上封死。
  static AppState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    final state = scope?.notifier ?? KunjingAiRuntime.state;
    if (state == null) {
      throw StateError(
        'AppScope 未找到，全局运行时也没初始化：'
        '请先 `await KunjingAiTranslateKit.initialize()`，'
        '再用 `KunjingAiTranslateKit.wrap(child: ...)` 包住 MaterialApp。',
      );
    }
    return state;
  }

  /// 只读一次，不建立依赖。给 onTap / 异步回调用。
  ///
  /// `of` 走的是 `dependOnInheritedWidgetOfExactType`，在 build 之外调用会给
  /// 当前 Element 挂上一个依赖 —— 回调里根本不会重建，这个依赖纯属噪音；
  /// 而且回调可能跑在页面已 dispose 之后，那时再 dependOn 会直接抛。
  static AppState? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()?.notifier ??
      KunjingAiRuntime.state;
}

/// SDK 全局运行时。
///
/// 只存一个字段：`initialize()` 装配好的那份 [AppState]。它让「客户没套
/// [AppScope] 也能跑」成立 —— 页面拿得到状态，只是不会自动重建。
///
/// 为什么不让 `KunjingAiTranslateKit` 直接持有、再让 [AppScope] 反过来读它：
/// 那个方向会形成 core → api → core 的循环依赖。这里放一个中立的持有者，
/// 两边都只依赖它。
class KunjingAiRuntime {
  const KunjingAiRuntime._();

  /// 由 `KunjingAiTranslateKit.initialize()` 赋值；测试可以自己塞一份。
  static AppState? state;

  /// 清空（测试 tearDown 用，避免用例之间互相污染）。
  static void reset() => state = null;
}
