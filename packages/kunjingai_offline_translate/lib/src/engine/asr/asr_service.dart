import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'onnx_asr_engine.dart';

/// 进程级共享的 ASR 会话。
///
/// 为什么要共享：Qwen3-ASR 0.6B 的 ONNX 会话占 750MB+，而且引擎本身是**串行**
/// 的（同一时刻只能跑一句，KV 缓存要复用）。听译页和面对面页各自 new 一个 =
/// 内存翻倍，中低端机直接 OOM；而这两页又不可能同时收音。共享一份才是对的。
///
/// 进程内不主动卸载：加载要好几秒，来回切页面每次重载的体验比自己占着内存更差。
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
  /// - `broken`：文件在，但缺件或加载失败 —— 要引导「删除后重新下载」
  /// - `ok`：可用
  String _issue = 'missing';

  Future<void>? _warm;

  bool get loading => _loading;
  bool get ready => _ready;
  String get issue => _issue;

  /// 包在磁盘上但不完整 / 建不起来。调用方据此让资源页退回可下载态 ——
  /// 「加载异常」不代表包坏了，不能把 961MB 的包退回去逼用户重下，
  /// 所以只有缺件这一种情况算 [broken]。
  bool get broken => _issue == 'broken';

  /// 预热模型。并发调用共享同一个 Future，不会重复加载。
  ///
  /// [trace] 可选：回报各阶段耗时（毫秒），给自检页和「启动即自检」用。
  /// **只对真正发起加载的那一次有效** —— 后来者拿到的是同一个 Future，
  /// 加载已经在跑，没有阶段可回报（回调不会补发，调用方别指望一定有值）。
  Future<void> warmUp({void Function(String stage, int ms)? trace}) {
    if (_ready) return Future<void>.value();
    return _warm ??= _load(trace).whenComplete(() => _warm = null);
  }

  Future<void> _load(void Function(String stage, int ms)? trace) async {
    _loading = true;
    notifyListeners();
    try {
      final sw = Stopwatch()..start();
      // 这一步不轻：要在候选目录里逐个 stat 文件、判断包是否完整（见 resolveModelDir）。
      // 900 MB 的包在 iOS 上走一遍就是几百毫秒，不能当成 0 成本。
      final dir = await resolveModelDir();
      trace?.call('scan', sw.elapsedMilliseconds);
      if (dir == null) return; // 原因已写进 _issue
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
    } catch (_) {
      // 文件齐了还建不起来（图与权重不匹配、内存不足…）：算「包坏了」，
      // 别让用户以为没下载过——资源页明明写着「占用 767 MB」。
      _issue = 'broken';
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
