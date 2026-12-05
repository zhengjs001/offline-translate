// 真机 TTS 无界面自检：不经过同意页 / 导航，直接加载模型并合成，把结果打到
// 屏幕和 logcat。用来回答两个不能在 x86 上回答的问题：
//   1. sherpa-onnx 的 Android 运行时能不能加载这份模型（不能的话是原生 SIGABRT，
//      Dart 侧 catch 不住，进程直接消失，只能靠「最后一条日志」定位到哪一步）；
//   2. 真机 RTF 到底多少（x86 四线程 fp32 0.27 / 静态 int8 0.13）。
//
// 用法（必须用守卫构建，别直接 flutter build）：
//   bash ~/.workbuddy/skills/build-guard/scripts/guarded_build.sh -- \
//        -t tool/tts_device_bench.dart
// 然后 adb install → adb shell am start → adb logcat | grep flutter

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_translate/engine/tts/melo_tts_engine.dart';

const List<String> _texts = <String>[
  '你好，欢迎使用译了么。',
  '今天天气不错，我们去公园散步吧。',
  '这是一段用于对比量化前后音质的测试语音，请仔细听清楚每个字。',
];

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const _BenchApp());
}

class _BenchApp extends StatefulWidget {
  const _BenchApp();

  @override
  State<_BenchApp> createState() => _BenchAppState();
}

class _BenchAppState extends State<_BenchApp> {
  final List<String> _lines = <String>[];
  final MeloTtsEngine _engine = MeloTtsEngine();

  @override
  void initState() {
    super.initState();
    // 首帧之后再跑，避免把原生建会话的阻塞算进启动。
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _log(String s) {
    // ignore: avoid_print
    print('[TTSCB] $s');
    if (!mounted) return;
    setState(() => _lines.add(s));
  }

  Future<void> _run() async {
    _log('engine=${MeloTtsEngine.packageId} supported=${MeloTtsEngine.isPlatformSupported}');

    final dir = await _engine.resolveModelDir();
    _log('dir=${dir?.path ?? "null"}');
    if (dir == null) {
      _log('DONE: 模型目录不存在，后面不用测了');
      return;
    }

    final t0 = DateTime.now();
    final ok = await _engine.ensureLoaded(threads: 2);
    final loadMs = DateTime.now().difference(t0).inMilliseconds;
    _log('ensureLoaded=$ok ${loadMs}ms');
    if (!ok) {
      _log('DONE: 建会话失败');
      return;
    }

    for (final text in _texts) {
      MeloPcm? pcm;
      try {
        pcm = await _engine.synthesize(text);
      } catch (e) {
        _log('synth 抛异常: $e');
        continue;
      }
      if (pcm == null) {
        _log('synth null: ${text.substring(0, 6)}…');
        continue;
      }
      final audioSec = pcm.duration.inMilliseconds / 1000.0;
      final rtf = audioSec <= 0 ? 0.0 : (pcm.elapsedMs / 1000.0) / audioSec;
      _log('audio=${audioSec.toStringAsFixed(2)}s '
          'elapsed=${pcm.elapsedMs}ms rtf=${rtf.toStringAsFixed(2)} '
          'sr=${pcm.sampleRate} peak=${_peak(pcm.samples).toStringAsFixed(3)}');
    }
    _log('DONE');
    await _engine.unload();
  }

  double _peak(Float32List s) {
    var m = 0.0;
    for (final v in s) {
      final a = v.abs();
      if (a > m) m = a;
    }
    return m;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        appBar: AppBar(title: const Text('TTS 真机自检')),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            for (final l in _lines)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Text(l, style: const TextStyle(fontSize: 13)),
              ),
          ],
        ),
      ),
    );
  }
}
