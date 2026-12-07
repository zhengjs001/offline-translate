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
/// 与自检页那套**同一口径**，日志里是这样一串：
/// ```
/// [F] 自动自检 触发（startup） rounds=20
/// [F] ASR 加载完成 6184ms footprint=970MB
/// [F] ASR 加载分解 scan=0ms probe=0ms encoder=791ms decoder=4240ms ...
/// [F] ASR 轮次 1/20 peak=1034MB tail=1035MB rtf=0.54 tokens=3
/// ...
/// [F] ASR 多轮汇总 rounds=20 peak首=1034MB peak末=... tail增长=+...MB rtf均=0.54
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

  /// 默认跑几轮推理。20 轮 ≈ 40 秒，够看出「收敛还是线性爬」。
  static const defaultRounds = 20;

  /// 有触发文件就跑一次，没有就立刻返回。**永远不抛异常**。
  ///
  /// 触发文件的内容可以带参数，一行一个 `key=value`：
  /// ```
  /// rounds=20
  /// ```
  static Future<void> maybeRun() async {
    if (_ranThisLaunch) return;
    _ranThisLaunch = true;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final trigger = File('${docs.path}/$triggerFile');
      if (!await trigger.exists()) return;
      // 先读参数再删：一次触发只对应一次实测，否则每次冷启动都重跑。
      var rounds = defaultRounds;
      try {
        final body = await trigger.readAsString();
        for (final line in body.split('\n')) {
          final t = line.trim();
          if (!t.contains('=')) continue;
          final kv = t.split('=');
          if (kv.length != 2 || kv[0].trim() != 'rounds') continue;
          final n = int.tryParse(kv[1].trim());
          if (n != null && n > 0) rounds = n > 50 ? 50 : n;
        }
      } catch (_) {
        // 读不出内容（空文件 / 编码问题）就用默认值，不影响触发本身。
      }
      await trigger.delete();
      await log('自动自检 触发（startup） rounds=$rounds');
      await _run(rounds);
    } catch (e) {
      await log('自动自检 异常: $e');
    }
  }

  static Future<void> _run(int rounds) async {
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

      // 逐轮跑同一段音频，看内存是**收敛**还是**线性爬**。
      //
      // 为什么要多轮：单次实测量到的是「一次推理的成本」，量不到「一百次之后还剩多少」。
      // 听译是长跑（连续几百轮），而 2026-12-07 的量测里已经看到苗头 ——
      // 同进程第二次推理的峰值比第一次高 42 MB，结束后也没回落。
      // 如果这是每轮都涨，半小时后必然撞 jetsam；如果第二轮就平了，那只是内存池扩容。
      //
      // 每轮都同步落盘（`sync: true`）：真爬上去被 SIGKILL 时，最后一行就是现场。
      const secs = 3;
      final pcm = _probePcm(seconds: secs);
      final peaks = <int>[];
      final tails = <int>[];
      final rtfs = <double>[];
      final total = Stopwatch()..start();
      for (var i = 1; i <= rounds; i++) {
        // 边跑边采峰值：ORT 的内存池、KV 缓存在 run 期间涨，结束后不一定立刻回落。
        var peak = await footprintMb();
        var busy = true;
        final ticker = Timer.periodic(const Duration(milliseconds: 200), (_) async {
          if (!busy) return;
          final m = await footprintMb();
          if (m > peak) peak = m;
        });
        final infer = Stopwatch()..start();
        final r = await asr.engine.transcribe(pcm, maxTokens: 24);
        infer.stop();
        busy = false;
        ticker.cancel();
        final tail = await footprintMb();
        if (tail > peak) peak = tail;
        final rtf = infer.elapsedMilliseconds / (secs * 1000);
        peaks.add(peak);
        tails.add(tail);
        rtfs.add(rtf);
        await log('ASR 轮次 $i/$rounds peak=${peak}MB tail=${tail}MB '
            'rtf=${rtf.toStringAsFixed(2)} tokens=${r.tokens}');
      }
      total.stop();
      final growth = tails.last - tails.first;
      await log('ASR 多轮汇总 rounds=$rounds '
          'peak首=${peaks.first}MB peak末=${peaks.last}MB peak最高=${peaks.reduce(math.max)}MB '
          'tail首=${tails.first}MB tail末=${tails.last}MB tail增长=${growth >= 0 ? '+' : ''}${growth}MB '
          'rtf均=${(rtfs.reduce((a, b) => a + b) / rtfs.length).toStringAsFixed(2)} '
          '总耗时=${(total.elapsedMilliseconds / 1000).toStringAsFixed(1)}s '
          'dir=${(bytes / 1048576).toStringAsFixed(0)}MB');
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
