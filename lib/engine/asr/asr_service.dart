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
  Future<void> warmUp() {
    if (_ready) return Future<void>.value();
    return _warm ??= _load().whenComplete(() => _warm = null);
  }

  Future<void> _load() async {
    _loading = true;
    notifyListeners();
    try {
      final dir = await resolveModelDir();
      if (dir == null) return; // 原因已写进 _issue
      await engine.ensureLoaded(dir.path);
      // 建完会话再空跑一次：ORT 的首次 run 要额外付算子 kernel、内存池、
      // 权重页、CPU 升频这几笔，不预热就全压在用户第一句话上。
      //
      // **必须在 `_ready = true` 之前完成**：预热期间引擎是 busy 的，用户此时
      // 点开始说话，`transcribe` 会抛 `ASR engine busy`，而识别链路是 catch 后
      // 静默返回 —— 那一句会凭空消失，用户完全无从察觉。
      //
      // 预热失败不否定「包可用」：加载本身已经成功，真实识别再去暴露问题，
      // 总好过把 1.1GB 的包判成「损坏」逼用户重下。
      try {
        await engine.warmUpInference();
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
    final ext = await getExternalStorageDirectory();
    if (ext != null) candidates.add(Directory('${ext.path}/models/$modelId'));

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

  Future<bool> _isComplete(Directory dir) async {
    for (final name in requiredFiles) {
      if (!await File('${dir.path}/$name').exists()) return false;
    }
    return _hasEncoder(dir);
  }

  /// 动态长度版优先，没有就认 fixed 版。
  Future<bool> _hasEncoder(Directory dir) async {
    if (await File('${dir.path}/$dynEncoderFile').exists()) return true;
    return File('${dir.path}/$fixedEncoderFile').exists();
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
