// 真机 TTS 无界面自检：不经过同意页 / 导航，直接加载模型并合成，把结果打到
// 屏幕和 logcat。用来回答三个不能在 PC 上回答的问题：
//   1. ONNX Runtime 的 Android 运行时能不能加载这份 **int8** 模型
//      （QLinearConv / DynamicQuantizeLSTM / 手工 DequantizeLinear 都是真机
//       才可能缺算子的地方；缺了会抛异常或直接 SIGABRT，Dart 侧 catch 不住）；
//   2. 真机 RTF 到底多少（PC 双线程 0.19~0.26）；
//   3. 真机产出的波形有没有 NaN（量化后 atan2 除零的典型症状是「全 NaN、不出声」）。
//
// 顺带把每句 WAV 落到外部私有目录，`adb pull` 出来就能用手机原地听：
//   /sdcard/Android/data/com.kunjing.yileme/files/tts_bench/*.wav
//
// 用法（必须用守卫构建，别直接 flutter build）：
//   bash ~/.workbuddy/skills/build-guard/scripts/guarded_build.sh -- \
//        -t tool/tts_device_bench.dart
// 然后 adb install → adb shell am start → adb logcat | grep -E "TTSCB|KokoroTts"

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/kokoro_tts_engine.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/pcm_utils.dart';
import 'package:path_provider/path_provider.dart';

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
  final KokoroTtsEngine _engine = KokoroTtsEngine();

  @override
  void initState() {
    super.initState();
    // 首帧之后再跑，避免把建会话的阻塞算进启动。
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _log(String s) {
    // ignore: avoid_print
    print('[TTSCB] $s');
    if (!mounted) return;
    setState(() => _lines.add(s));
  }

  Future<void> _run() async {
    _log('engine=${KokoroTtsEngine.packageId} '
        'supported=${KokoroTtsEngine.isPlatformSupported}');

    final dir = await _engine.resolveModelDir();
    _log('dir=${dir?.path ?? "null"}');
    if (dir == null) {
      _log('DONE: 模型目录不存在（包没下 / 没解压）');
      return;
    }

    final t0 = DateTime.now();
    final ok = await _engine.ensureLoaded();
    final loadMs = DateTime.now().difference(t0).inMilliseconds;
    _log('ensureLoaded=$ok ${loadMs}ms');
    if (!ok) {
      _log('DONE: 建会话失败（多半是 ORT 缺算子或音素表读不出来）');
      return;
    }

    // 每句 WAV 都落盘，便于 adb pull 后原地听真机效果。
    Directory? outDir;
    try {
      final ext = await getExternalStorageDirectory();
      final root = ext ?? await getApplicationSupportDirectory();
      outDir = Directory('${root.path}/tts_bench');
      if (!await outDir.exists()) await outDir.create(recursive: true);
      _log('wav 输出目录=${outDir.path}');
    } catch (e) {
      _log('建输出目录失败: $e');
    }

    for (var i = 0; i < _texts.length; i++) {
      final text = _texts[i];
      KokoroPcm? pcm;
      try {
        pcm = await _engine.synthesize(text);
      } catch (e) {
        _log('synth 抛异常: $e');
        continue;
      }
      if (pcm == null) {
        _log('synth null: ${text.substring(0, 6)}…（音素为空 / 已取消）');
        continue;
      }
      final audioSec = pcm.duration.inMilliseconds / 1000.0;
      final rtf = audioSec <= 0 ? 0.0 : (pcm.elapsedMs / 1000.0) / audioSec;
      _log('audio=${audioSec.toStringAsFixed(2)}s '
          'elapsed=${pcm.elapsedMs}ms rtf=${rtf.toStringAsFixed(2)} '
          'sr=${pcm.sampleRate} peak=${_peak(pcm.samples).toStringAsFixed(3)} '
          'nan=${_nanCount(pcm.samples)}');
      if (outDir != null) {
        try {
          final wav = PcmUtils.toWav(pcm.samples, sampleRate: pcm.sampleRate);
          final f = File('${outDir.path}/bench_$i.wav');
          await f.writeAsBytes(wav, flush: true);
          _log('  已写 ${f.path} (${(wav.length / 1024).round()} KB)');
        } catch (e) {
          _log('  写 wav 失败: $e');
        }
      }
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

  int _nanCount(Float32List s) {
    var n = 0;
    for (final v in s) {
      if (v.isNaN || v.isInfinite) n++;
    }
    return n;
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
