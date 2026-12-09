import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/diag.dart';
import '../tts/tts_service.dart';
import 'onnx_asr_engine.dart';

/// 进程级共享的 ASR 会话。
///
/// 为什么要共享：Qwen3-ASR 0.6B 的 ONNX 会话占 750MB+，而且引擎本身是**串行**
/// 的（同一时刻只能跑一句，KV 缓存要复用）。听译页和面对面页各自 new 一个 =
/// 内存翻倍，中低端机直接 OOM；而这两页又不可能同时收音。共享一份才是对的。
///
/// **可以主动卸载**（12-08 改）：早先的结论是「进程内不主动卸载，来回切页每次
/// 重载的体验比自己占着内存更差」—— 那是 MT 还是 ML Kit（几乎不占内存）时的账。
/// 现在 MT 可换成 Qwen3-0.6B int8，常驻 781 MB，两者相加 1.83 GB 就贴到 jetsam 线。
///
/// 但**不是互相让位**。上一版让 ASR 与 MT 在加载前互踢，结果语音页跟着所选引擎走
/// 之后两者会打乒乓（ASR 加载踢 MT → 页面翻译前 MT 又踢 ASR → ……），每轮 750 MB
/// 级 mmap + close，真机直接闪退。现在的规则是「**离开才还**」：
/// ① 语音页期间两者共存，靠 [voiceUiActive] 让 Qwen3 加载时**不要**踢 ASR；
/// ② 最后一个语音页 `dispose` 后走 [onVoiceUiIdle]，由 `AppState` 判断要不要卸；
/// ③ 不在语音页时 Qwen3 加载仍会先 [unload] 掉 ASR（先释放再 mmap，顺序不能反）。
class AsrService extends ChangeNotifier {
  AsrService._();

  static final AsrService instance = AsrService._();

  /// 资源包必须齐这几个文件才算能跑。
  ///
  /// **encoder 是二选一**，不在这里列：新包只带动态长度版
  /// `asr_encoder_dyn_int8.onnx`（184MB），老包只有 fixed 版（191MB）。
  /// 早先把 fixed 写死成必需项，等于逼着新包也把 191MB 的 fixed 一起下下来，
  /// 白占体积、还多一个下载失败点。判定见 [_hasEncoder]。
  static const List<String> requiredFiles = [
    'asr_decoder_int8.onnx',
    'token_embedding.bin',
    'vocab.json',
  ];

  /// 两种 encoder 的文件名，`ensureLoaded` 内部也是按这个优先级挑的。
  static const String dynEncoderFile = 'asr_encoder_dyn_int8.onnx';
  static const String fixedEncoderFile = 'asr_encoder_fixed_int8.onnx';

  static const String modelId = 'asr.qwen3-asr-0.6b';

  final OnnxAsrEngine engine = OnnxAsrEngine();

  bool _loading = false;
  bool _ready = false;

  /// - `missing`：目录里连 encoder 都没有 —— 确实没下载
  /// - `broken`：文件在，但**缺件** —— 要引导「删除后重新下载」
  /// - `failed`：文件齐了，但**建不起会话**（图与权重不匹配 / 内存不够）——
  ///   重下同一个包没有意义，只能重试或换机器。**必须和 `broken` 分开**：
  ///   混在一起会把一份完好的 909 MB 包退回 idle，触发整包重下，
  ///   而重下完照样建不起来，变成「下了一遍又一遍还是不能用」。
  /// - `ok`：可用
  String _issue = 'missing';

  Future<void>? _warm;

  /// 语音页（同传听译 / 面对面）当前是否在前台。
  ///
  /// 用途只有一个：**Qwen3 MT 加载前要不要把 ASR 的 1.05 GB 还回去**。
  /// 在语音页里不能还（ASR 正是这两页要用的），不在语音页时还了才安全 ——
  /// 两块大内存同时驻留就是 jetsam 闪退。
  ///
  /// 用计数而不是 bool：两页之间跳转时可能同时挂在树上。
  static int _voiceUiDepth = 0;
  static bool get voiceUiActive => _voiceUiDepth > 0;

  /// 语音页 `initState` / `dispose` 成对调用。
  static void enterVoiceUi() {
    _voiceUiDepth++;
    unawaited(diagLog('asr: 进语音页 depth=$_voiceUiDepth'));
  }

  /// 最后一个语音页走掉时通知 [onVoiceUiIdle]。
  ///
  /// 要不要真卸由 `AppState` 决定（装了 Qwen3 才需要让位；ML Kit 几乎不占内存，
  /// 留着能省 4.8 s 重载）。这里不硬编码，免得 engine 层反向依赖 core。
  static void exitVoiceUi() {
    if (_voiceUiDepth > 0) _voiceUiDepth--;
    unawaited(diagLog('asr: 离语音页 depth=$_voiceUiDepth'));
    if (_voiceUiDepth == 0) {
      final f = onVoiceUiIdle;
      if (f != null) unawaited(f());
    }
  }

  /// 语音页全部离开时的回调，由 `AppState` 装配。
  static Future<void> Function()? onVoiceUiIdle;

  bool get loading => _loading;
  bool get ready => _ready;
  String get issue => _issue;

  /// 包在磁盘上**缺件**。调用方据此让资源页退回可下载态 ——
  /// 「加载异常」不代表包坏了，不能把 961MB 的包退回去逼用户重下，
  /// 所以只有缺件这一种情况算 [broken]。
  bool get broken => _issue == 'broken';

  /// 文件齐了但建不起会话（图与权重不匹配 / 内存不够）。**不能退回可下载态**，
  /// 重下同一个包不会有任何变化。
  bool get failed => _issue == 'failed';

  /// 预热模型。并发调用共享同一个 Future，不会重复加载。
  ///
  /// [trace] 可选：回报各阶段耗时（毫秒），给自检页和「启动即自检」用。
  /// **只对真正发起加载的那一次有效** —— 后来者拿到的是同一个 Future，
  /// 加载已经在跑，没有阶段可回报（回调不会补发，调用方别指望一定有值）。
  Future<void> warmUp({void Function(String stage, int ms)? trace}) {
    if (_ready) return Future<void>.value();
    return _warm ??= _load(trace).whenComplete(() => _warm = null);
  }

  /// 释放 Session 占的 ~1.05 GB，把内存还给系统；下次 [warmUp] 会重新加载。
  ///
  /// 原先的注释写的是「进程内不主动卸载，来回切页面重载 4.8 s 更亏」——
  /// 那是 MT 只有 ML Kit（几乎不占内存）时的结论。现在 Qwen3 MT 要 781 MB，
  /// **共存就是闪退**，重载 4.8 s 是必须付的代价。
  ///
  /// 判「是否可卸」用 [_ready] 而不是 [_loading]：正在加载时卸载会和
  /// `ensureLoaded` 抢同一个 OrtSession，直接把进程带崩，所以宁可不卸。
  ///
  /// **但 `_ready` false 不等于「没东西可卸」**：加载半途抛异常时 `_ready` 还是
  /// false，encoder / decoder 却已经建好了。这里若照样早退，那份 660 MB 就永远
  /// 收不回来 —— 12-08 语音页「越用越崩」正是这条路径。所以调用 `dispose()` 不设
  /// 前提，它内部按 `_encoderReady`/`_decoderReady` 判断，没建过就是空操作。
  Future<void> unload({String reason = '', bool force = false}) async {
    // **语音页在场时不许卸**：同传/面对面里 ASR 一卸，下一次识别就得重载，
    // 而重载会再 mmap 880 MB —— 18:24 的日志里就是这么抖的：1732 → 905 → 1743，
    // 中途还夹着一次 3 秒的空窗。这种反复装卸既慢又逼近 jetsam 线。
    // 唯一的合法入口是 `onVoiceUiIdle` 的延迟回调，那时计数已经是 0。
    if (voiceUiActive && !force) {
      await diagLog('asr: 跳过卸载（语音页在场）reason=$reason');
      return;
    }
    final wasReady = _ready;
    _ready = false;
    final fp = await diagFootprintMb();
    try {
      await engine.dispose();
    } catch (e) {
      debugPrint('[ASR] 卸载失败（忽略）: $e');
    }
    await diagLog('asr: 已卸载 reason=$reason 前=${fp}MB 后=${await diagFootprintMb()}MB');
    if (wasReady) notifyListeners();
  }

  Future<void> _load(void Function(String stage, int ms)? trace) async {
    _loading = true;
    notifyListeners();
    try {
      final sw = Stopwatch()..start();
      final boot = Stopwatch()..start();
      // 先把别人的大内存还回去再要这 1.05 GB。
      //
      // 这一步不轻：要在候选目录里逐个 stat 文件、判断包是否完整（见 resolveModelDir）。
      // 900 MB 的包在 iOS 上走一遍就是几百毫秒，不能当成 0 成本。
      final dir = await resolveModelDir();
      trace?.call('scan', sw.elapsedMilliseconds);
      if (dir == null) return; // 原因已写进 _issue
      // mmap 前先同步落一行：这一步要申请 750 MB+，iOS 上被 SIGKILL 时异步写
      // 的队列会整批丢掉。日志最后一行停在这里 = 死在加载里，不必再猜。
      await diagLog('asr: 开始加载 (${boot.elapsedMilliseconds}ms 扫描完) '
          'footprint=${await diagFootprintMb()}MB', sync: true);
      // TTS 会话按设计是可牺牲的，ASR 不是 —— 放不下就让 TTS 先还。
      //
      // 12-09 12:26 真机闪退：12:23 Supertonic 建在 1938 MB 上，12:26 回语音页
      // 这里再 mmap 791 MB（1194 → 1985，随后 2070），SIGKILL 且不落 .ips。
      // 那时 TTS 没有任何释放点（`dispose` 全工程无调用点），闸门也只管建不管还。
      await TtsService.instance.releaseIfTight(needMb: 800, reason: 'asr-load');
      await engine.ensureLoaded(dir.path, trace: trace);
      // 建完会话再空跑一次：ORT 的首次 run 要额外付算子 kernel、内存池、
      // 权重页、CPU 升频这几笔，不预热就全压在用户第一句话上。
      //
      // **必须在 `_ready = true` 之前完成**：预热期间引擎是 busy 的，用户此时
      // 点开始说话，`transcribe` 会抛 `ASR engine busy`，而识别链路是 catch 后
      // 静默返回 —— 那一句会凭空消失，用户完全无从察觉。
      //
      // 预热失败不否定「包可用」：加载本身已经成功，真实识别再去暴露问题，
      // 总好过把 1.1GB 的包判成「损坏」逼用户重下。
      sw.reset();
      try {
        await engine.warmUpInference();
        trace?.call('warmrun', sw.elapsedMilliseconds);
      } catch (e) {
        debugPrint('[ASR] 预热失败（不影响可用性）: $e');
      }
      _ready = true;
      _issue = 'ok';
      await diagLog('asr: 就绪 ${boot.elapsedMilliseconds}ms');
    } catch (e) {
      // 文件齐了还建不起来：ORT 建会话失败（图与权重不匹配）、或 mmap 阶段被
      // 系统掐掉内存。这两种都不是「包缺文件」，但此刻确实不可用。
      //
      // **必须留痕**：以前这里是 `catch (_)`，异常被彻底吞掉，真机上只剩一句
      // 「资源包不完整，请删除后重新下载」—— 分不清是缺件、图不匹配还是 OOM，
      // 排查只能靠猜。909 MB 的包让用户删掉重下是最后手段，不能是默认解释。
      _issue = 'failed';
      await diagLog('asr: 加载失败 ${e.runtimeType}: $e', sync: true);
      // 半途建好的会话立刻还回去。失败原因大概率就是内存不够，占着不放只会
      // 让下一次重试从更差的位置起跑；`dispose()` 按标记判断，没建过就是空操作。
      try {
        await engine.dispose();
      } catch (_) {
        // 清理失败不影响「已经失败」这个结论。
      }
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// 模型目录：优先应用私有 support 目录（正式下载落点），
  /// 回退外部私有目录（开发期 adb push，release 包也能读到）。
  ///
  /// **要按完整度挑，不能只看 encoder**：升级后旧包可能缺新文件，
  /// 只看 encoder 会挑中旧包直接加载失败，而外部目录里明明有一份完整的。
  Future<Directory?> resolveModelDir() async {
    final candidates = <Directory>[];
    final support = await getApplicationSupportDirectory();
    candidates.add(Directory('${support.path}/models/$modelId'));
    // 外部私有目录只有 Android 有；iOS / 桌面调它直接抛 UnsupportedError。
    // 不能因为「取不到退路」就把整个加载判成失败 —— 那会让 iOS 上永远显示
    // 「资源包不完整，请删除后重新下载」，而包其实好端端在主目录里。
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null) candidates.add(Directory('${ext.path}/models/$modelId'));
    } catch (_) {
      // 没有外部目录就当没有这条退路。
    }

    Directory? partial;
    for (final d in candidates) {
      if (await _isComplete(d)) return d;
      if (partial == null && await _hasEncoder(d)) {
        partial = d;
      }
    }
    _issue = partial == null ? 'missing' : 'broken';
    return null;
  }

  /// 判断包里该有的文件在不在。
  ///
  /// 用**同步** `existsSync`：这里总共只做 4 次 stat（3 个必需文件 + encoder），
  /// 又在冷启动路径上只跑一次，几毫秒。换成异步 `await File.exists()` 反而把
  /// 「包在不在」这件事挂到事件循环上 —— 首帧拿不到结论，底部先显示「加载中」，
  /// 而且 widget 测试的 FakeAsync 里真实 IO 不会推进，`loading` 会永远为真，
  /// 加载环一直转、`pumpAndSettle` 全部超时（adapt / golden / conn_badge 等 9 处）。
  Future<bool> _isComplete(Directory dir) async {
    for (final name in requiredFiles) {
      if (!File('${dir.path}/$name').existsSync()) return false;
    }
    return _hasEncoder(dir);
  }

  /// 动态长度版优先，没有就认 fixed 版。
  Future<bool> _hasEncoder(Directory dir) async {
    if (File('${dir.path}/$dynEncoderFile').existsSync()) return true;
    return File('${dir.path}/$fixedEncoderFile').existsSync();
  }

  /// 宣传图模式（[kPromoShots]）/ 测试用：假装模型已就绪。
  ///
  /// 商店图里出现「语音模型加载中…」很滑稽，所以 promo 构建直接标成就绪。
  void markReady() {
    _ready = true;
    _issue = 'ok';
    notifyListeners();
  }

  @visibleForTesting
  void debugReset() {
    _ready = false;
    _loading = false;
    _issue = 'missing';
    _warm = null;
    notifyListeners();
  }
}
