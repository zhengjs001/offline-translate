import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../engine/asr/asr_service.dart';
import '../engine/mt/qwen3_translator.dart';
import '../engine/tts/tts_service.dart';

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
      // 是否在 ASR 之后追加「再加载 Qwen3 MT」的组合实测。默认关：3 GB 机型上
      // 这一步大概率直接把进程打死，不能让它成为自检的默认行为。
      var probeMt = false;
      // 双驻留之后再连翻几句，用来量「每翻一句涨多少」。0 = 不跑。
      var mtLoops = 0;
      var probeVary = false;
      // 再往后叠 TTS（Supertonic 380 MB / Kokoro 91 MB）。语音页是三个引擎
      // 同时在册的，只测两个永远对不上真机崩溃现场。
      var probeTts = false;
      try {
        final body = await trigger.readAsString();
        for (final line in body.split('\n')) {
          final t = line.trim();
          if (!t.contains('=')) continue;
          final kv = t.split('=');
          if (kv.length != 2) continue;
          final key = kv[0].trim();
          if (key == 'rounds') {
            final n = int.tryParse(kv[1].trim());
            if (n != null && n > 0) rounds = n > 50 ? 50 : n;
          } else if (key == 'mt') {
            final v = kv[1].trim().toLowerCase();
            probeMt = v == '1' || v == 'true' || v == 'yes';
          } else if (key == 'vary') {
            final v = kv[1].trim().toLowerCase();
            probeVary = v == '1' || v == 'true' || v == 'yes';
          } else if (key == 'tts') {
            final v = kv[1].trim().toLowerCase();
            probeTts = v == '1' || v == 'true' || v == 'yes';
          } else if (key == 'mtloop') {
            final n = int.tryParse(kv[1].trim());
            if (n != null && n > 0) mtLoops = n > 30 ? 30 : n;
          }
        }
      } catch (_) {
        // 读不出内容（空文件 / 编码问题）就用默认值，不影响触发本身。
      }
      await trigger.delete();
      if (mtLoops > 0) probeMt = true;
      await log('自动自检 触发（startup） rounds=$rounds mt=$probeMt '
          'mtloop=$mtLoops vary=$probeVary tts=$probeTts');
      await _run(rounds,
          probeMt: probeMt,
          mtLoops: mtLoops,
          vary: probeVary,
          probeTts: probeTts);
    } catch (e) {
      await log('自动自检 异常: $e');
    }
  }

  static Future<void> _run(int rounds,
      {bool probeMt = false,
      int mtLoops = 0,
      bool vary = false,
      bool probeTts = false}) async {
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
      final stageMb = <String, int>{};
      final sw = Stopwatch()..start();
      await asr.warmUp(trace: (stage, ms) {
        stages[stage] = ms;
        // 回调本身是同步的，读 footprint 要过通道，只能异步补记。
        // 每个阶段之后引擎都要 await 几百毫秒到几秒（建会话 / 读 embedding），
        // 所以这次补读一定在下一阶段重活之前落地，归属不会串台。
        footprintMb().then((m) => stageMb[stage] = m);
      });
      sw.stop();
      // 留一拍让末尾几个补读落袋，否则 bpe / warmrun 那两行会缺。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final after = await footprintMb();
      await log('ASR 加载完成 ${sw.elapsedMilliseconds}ms footprint=${after}MB');
      if (stages.isNotEmpty) {
        await log('ASR 加载分解 ${stages.entries.map((e) => '${e.key}=${e.value}ms').join(' ')}');
      }
      if (stageMb.isNotEmpty) {
        await log('ASR 分阶段内存 ${stageMb.entries.map((e) => '${e.key}=${e.value}MB').join(' ')}');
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
      final peaks = <int>[];
      final tails = <int>[];
      final rtfs = <double>[];
      final total = Stopwatch()..start();
      for (var i = 1; i <= rounds; i++) {
        // `vary=true` 时每轮换一个音频长度。真机上每句话的字数都不一样，
        // 动态 encoder 的输入形状也就每句都不同 —— ORT 的 arena 是按形状分块
        // 的，形状越多池子越大且只增不减。定长探针复现不了这个。
        // vary：在固定 5 种时长之间循环。目的是区分「形状缓存（见全了就停）」
        // 和「真泄漏（每轮都涨）」—— 递增长度只能看出在涨，看不出会不会停。
        const varySet = [6.0, 9.0, 12.0, 16.0, 22.0];
        final secsThis = vary ? varySet[(i - 1) % varySet.length] : 3.0;
        final pcm = _probePcm(seconds: secsThis);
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
        final rtf = infer.elapsedMilliseconds / (secsThis * 1000);
        peaks.add(peak);
        tails.add(tail);
        rtfs.add(rtf);
        await log('ASR 轮次 $i/$rounds peak=${peak}MB tail=${tail}MB '
            'rtf=${rtf.toStringAsFixed(2)} tokens=${r.tokens} '
            '时长=${secsThis.toStringAsFixed(2)}s');
      }
      total.stop();
      final growth = tails.last - tails.first;
      await log('ASR 多轮汇总 rounds=$rounds '
          'peak首=${peaks.first}MB peak末=${peaks.last}MB peak最高=${peaks.reduce(math.max)}MB '
          'tail首=${tails.first}MB tail末=${tails.last}MB tail增长=${growth >= 0 ? '+' : ''}${growth}MB '
          'rtf均=${(rtfs.reduce((a, b) => a + b) / rtfs.length).toStringAsFixed(2)} '
          '总耗时=${(total.elapsedMilliseconds / 1000).toStringAsFixed(1)}s '
          'dir=${(bytes / 1048576).toStringAsFixed(0)}MB');
      if (!probeMt) return;

      // ---- 组合实测：ASR 已驻留，再加载 Qwen3 MT ----
      //
      // 复刻 12-08 18:04 那次闪退，但把「用户手动操作」换成确定性步骤：
      // 先量 ASR 单独占多少，再量两个引擎同时在册多少，最后量 `unload()`
      // 到底还给系统多少 —— 最后这个数就是这次优化的核心问题（旧数据只还 91 MB）。
      //
      // `enterVoiceUi()` 是必须的：否则 `Qwen3TranslatorEngine._load()` 会先
      // 把 ASR 卸掉（非语音页策略），那就量不到共存，量到的是串行。
      AsrService.enterVoiceUi();
      final mt = Qwen3TranslatorEngine();
      await log('组合实测 MT 加载前 footprint=${await footprintMb()}MB');
      final msw = Stopwatch()..start();
      await mt.warmUp();
      msw.stop();
      await log('组合实测 ASR+MT 双驻留 footprint=${await footprintMb()}MB '
          '建会话=${msw.elapsedMilliseconds}ms isLoaded=${mt.isLoaded}');

      // ---- 逐句翻译的内存漂移 ----
      //
      // 12-08 18:56 真机：MT 就绪 1443 MB，之后每翻一句涨 150~200 MB，17 秒后
      // 被判 1924 MB 杀掉。这里把「用一会儿」换成确定性的 N 句，句子长度递增，
      // 每句之后落一行 footprint —— 增长就落在某一句上，不用再猜。
      if (mtLoops > 0) {
        final texts = [
          '你好。',
          '请把会议纪要发我一份。',
          '这个方案我原则上同意，但预算还需要再核一遍。',
          '刚才那批货的质检报告出来了吗？麻烦今天下班前发我。',
          'The shipment is delayed due to bad weather, please update the customer.',
          '你明天下午三点有空吗？',
        ];
        await log('MT 逐句漂移 开始 loops=$mtLoops base=${await footprintMb()}MB');
        for (var i = 0; i < mtLoops; i++) {
          final t = texts[i % texts.length];
          final en = i.isEven;
          final sw2 = Stopwatch()..start();
          try {
            await mt.translate(
              t,
              sourceLang: en ? 'en' : 'zh',
              targetLang: en ? 'zh' : 'en',
            );
            await log('MT 逐句漂移 #${i + 1} ${sw2.elapsedMilliseconds}ms '
                'footprint=${await footprintMb()}MB 长度=${t.length}');
          } catch (e) {
            await log('MT 逐句漂移 #${i + 1} 失败 ${e.runtimeType}: $e');
          }
        }
      }

      // ---- TTS：语音页里的第三个常驻引擎 ----
      //
      // 12-09 09:29 的崩溃现场：ASR+MT 双就绪 1444 MB，播报第一句英文译文后
      // 3 秒内冲到 1942，之后再没回落。听译页 initState 里 `TtsService.warmUp()`
      // 与 ASR/MT 一起预热，而英文播报走 Supertonic（380 MB / 四张图）。
      // 这一段把「第三个引擎进来之后到底多少」量出来，不再靠跳变反推。
      if (probeTts) {
        final tts = TtsService.instance;
        await log('TTS 实测 加载前 footprint=${await footprintMb()}MB');
        var sw3 = Stopwatch()..start();
        await tts.warmUp(lang: 'en'); // en → multi 路由 → Supertonic 380 MB
        await log('TTS 实测 Supertonic 就绪 ${sw3.elapsedMilliseconds}ms '
            'footprint=${await footprintMb()}MB');
        sw3 = Stopwatch()..start();
        await tts.warmUp(lang: 'zh'); // zh → Kokoro 91 MB
        await log('TTS 实测 加 Kokoro 后 ${sw3.elapsedMilliseconds}ms '
            'footprint=${await footprintMb()}MB（三引擎 + 双 TTS 全驻留）');
        await tts.dispose();
        await log('TTS 实测 释放后 footprint=${await footprintMb()}MB');
      }

      await mt.dispose();
      await log('组合实测 MT 释放后 footprint=${await footprintMb()}MB');
      await asr.unload();
      AsrService.exitVoiceUi();
      await log('组合实测 ASR 卸载后 footprint=${await footprintMb()}MB');
    } catch (e) {
      await log('ASR 实测异常: $e');
    }
  }

  /// 低幅双音探针（约 -34 dBFS），与引擎自带预热信号同款。
  ///
  /// 不能用全零：mel 会对 `log(0)` 出 -inf，全静音还会被裁成极少帧。
  /// 它测的是**性能**（RTF / 内存），不是准确率 —— 双音本来识别不出词。
  static Float32List _probePcm({double seconds = 3}) {
    const rate = 16000;
    final n = (rate * seconds).round();
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / rate;
      pcm[i] = 0.02 * math.sin(2 * math.pi * 440 * t) +
          0.01 * math.sin(2 * math.pi * 1200 * t);
    }
    return pcm;
  }
}
