import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../engine/asr/asr_service.dart';

/// 启动即自检：容器里存在 `Documents/auto_probe` 就自动跑一次 ASR 实测。
///
/// ## 为什么需要这个
///
/// iOS 这条线是「Windows 写代码 → GitHub Actions 编译 → TestFlight 装机」，
/// **没有调试器，也点不了屏幕**（Windows 上没有 Xcode，iOS 的 UI 自动化起不来）。
/// 手工验证要走 我的 → 关于 → 版本号×7 → 自检页 → ASR 实测 五步，
/// 每一步都得有人举着手机 —— 一夜只能跑几轮，而内存这类问题恰恰要反复量。
///
/// 有了它，验证流程变成：往 App 容器里放一个空文件（USB / AFC 就能写）
/// → 重开 App → 读 `diag.log`。人和机器都不必碰屏幕。
///
/// ## 生产环境是惰性的
///
/// 只做一次 `exists()`（毫秒级），文件不存在就直接返回 —— 不会加载那 900 MB 的
/// 模型。所以它有资格留在正式包里，不必用 `kDebugMode` 包起来（TestFlight 是
/// release 构建，`kDebugMode` 为 false，包住反而用不了）。
///
/// ## 输出格式
///
/// 与自检页那套**同一口径**，日志里是这三行：
/// ```
/// [F] 自动自检 触发（startup）
/// [F] ASR 加载完成 5929ms footprint=989MB
/// [F] ASR 实测 peak=1020MB rtf=0.53 tail=1033MB tokens=3
/// ```
/// 改动探针逻辑时**两处一起改**（另一处是 `self_check_page._probeAsr`），
/// 否则页面显示和日志会对不上。
class AutoAsrProbe {
  AutoAsrProbe._();

  /// 触发文件名。放在 Documents 下是因为：iOS 上 `getApplicationDocumentsDirectory()`
  /// 就是沙盒的 `Documents/`，而 `Documents/` 是整个容器里**唯一**能通过
  /// house_arrest 稳定访问到的位置（整容器访问也行，但 Documents 最不容易踩权限）。
  static const triggerFile = 'auto_probe';

  static const _channel = MethodChannel('kunjingai/system');

  /// 每次进程只跑一次：Flutter 重建引擎时 `initialize` 会被再调一遍。
  static bool _ranThisLaunch = false;

  /// 同步写一行日志。用 `sync: true` —— 内存打满时进程会被 SIGKILL，
  /// 异步写的队列会整批丢掉，那正好是最需要留证据的时刻。
  static Future<void> log(String text) async {
    try {
      await _channel.invokeMethod<void>('appendDiagLog', {'text': text, 'sync': true});
    } catch (_) {
      // 通道没起来（桌面 / 单测）就只留 debugPrint，不能让自检本身把 App 搞挂。
      // ignore: avoid_print
      print('[auto-probe] $text');
    }
  }

  static Future<int> footprintMb() async {
    try {
      final v = await _channel.invokeMethod<int>('memFootprintMb');
      return v ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// 有触发文件就跑一次，没有就立刻返回。**永远不抛异常**。
  static Future<void> maybeRun() async {
    if (_ranThisLaunch) return;
    _ranThisLaunch = true;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final trigger = File('${docs.path}/$triggerFile');
      if (!await trigger.exists()) return;
      // 先删再跑：一次触发只对应一次实测。否则每次冷启动都重跑一遍 6 秒的加载。
      await trigger.delete();
      await log('自动自检 触发（startup）');
      await _run();
    } catch (e) {
      await log('自动自检 异常: $e');
    }
  }

  static Future<void> _run() async {
    final asr = AsrService.instance;
    final dir = await asr.resolveModelDir();
    if (dir == null) {
      await log('ASR 实测中止：模型不在盘（${asr.issue}）');
      return;
    }
    var bytes = 0;
    await for (final e in dir.list(followLinks: false)) {
      if (e is File) bytes += await e.length();
    }

    try {
      final before = await footprintMb();
      await log('ASR 加载开始 footprint=${before}MB');
      final stages = <String, int>{};
      final sw = Stopwatch()..start();
      await asr.warmUp(trace: (stage, ms) => stages[stage] = ms);
      sw.stop();
      final after = await footprintMb();
      await log('ASR 加载完成 ${sw.elapsedMilliseconds}ms footprint=${after}MB');
      if (stages.isNotEmpty) {
        await log('ASR 加载分解 ${stages.entries.map((e) => '${e.key}=${e.value}ms').join(' ')}');
      }
      if (!asr.ready) {
        await log('ASR 实测中止：加载失败（${asr.issue}）');
        return;
      }

      // 边跑边采峰值：ORT 的内存池、KV 缓存在 run 期间涨，结束后不一定立刻回落。
      const secs = 3;
      var peak = await footprintMb();
      var busy = true;
      final ticker = Timer.periodic(const Duration(milliseconds: 200), (_) async {
        if (!busy) return;
        final m = await footprintMb();
        if (m > peak) peak = m;
      });
      final pcm = _probePcm(seconds: secs);
      final infer = Stopwatch()..start();
      final r = await asr.engine.transcribe(pcm, maxTokens: 24);
      infer.stop();
      busy = false;
      ticker.cancel();
      final tail = await footprintMb();
      final rtf = infer.elapsedMilliseconds / (secs * 1000);
      await log('ASR 实测 peak=${peak}MB rtf=${rtf.toStringAsFixed(2)} '
          'tail=${tail}MB tokens=${r.tokens} dir=${(bytes / 1048576).toStringAsFixed(0)}MB');
    } catch (e) {
      await log('ASR 实测异常: $e');
    }
  }

  /// 低幅双音探针（约 -34 dBFS），与引擎自带预热信号同款。
  ///
  /// 不能用全零：mel 会对 `log(0)` 出 -inf，全静音还会被裁成极少帧。
  /// 它测的是**性能**（RTF / 内存），不是准确率 —— 双音本来识别不出词。
  static Float32List _probePcm({int seconds = 3}) {
    const rate = 16000;
    final n = rate * seconds;
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / rate;
      pcm[i] = 0.02 * math.sin(2 * math.pi * 440 * t) +
          0.01 * math.sin(2 * math.pi * 1200 * t);
    }
    return pcm;
  }
}
