import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'package:offline_translate/engine/asr/onnx_asr_engine.dart';
import 'package:offline_translate/engine/asr/wav.dart';
import 'package:offline_translate/engine/tts/moss_tts_engine.dart';
import 'package:offline_translate/engine/tts/pcm_utils.dart';

/// 真机推理探针（开发用，不进发布包）。
///
/// 为什么不用 `flutter test integration_test/`：那套要 flutter 工具连设备，
/// 当前环境的安全策略禁了 flutter 调 `reg.exe`，跑不起来。这里换个更土但更硬的
/// 办法——打成普通 APK，结果同时打到 logcat 与屏幕。
///
/// ```
/// flutter build apk --release --split-per-abi -t tool/probe/asr_probe.dart
/// adb install -r build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
/// adb logcat -s flutter | grep -E "PROBE|ASR"
/// ```
///
/// WAV 放 `/sdcard/Android/data/com.kunjing.yileme/files/wav/`（adb push 即可）。
const _wavDir = '/storage/emulated/0/Android/data/com.kunjing.yileme/files/wav';
const _pkgId = 'asr.qwen3-asr-0.6b';

/// 模型目录要和听译页一致：正式下载落在**应用私有** support 目录，
/// 开发期 adb push 只到得了外部私有目录，两个都要找。
/// 早期探针写死外部目录，于是「App 里下过模型、探针却说找不到」。
Future<String?> _modelDir(String id) async {
  final support = await getApplicationSupportDirectory();
  final candidates = <String>['${support.path}/models/$id'];
  final ext = await getExternalStorageDirectory();
  if (ext != null) candidates.add('${ext.path}/models/$id');
  for (final d in candidates) {
    if (await Directory(d).exists()) {
      final n = await Directory(d).list().length;
      if (n > 0) return d;
    }
  }
  return null;
}

const _ttsTexts = [
  '欢迎使用离线翻译，这句话是本地合成的。',
  '请把这句话翻译成英文：我们明天上午九点在三楼会议室开会。',
  '2030年12月2日，晴，气温25度。',
];

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 分段计时现在是编译期开关：用
  //   flutter run --target tool/probe/asr_probe.dart --dart-define=ASR_VERBOSE=true
  // 启动才有 trace。默认 false 时它是常量，AOT 会把整段打点消掉。
  runApp(const _ProbeApp());
}

class _ProbeApp extends StatelessWidget {
  const _ProbeApp();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('推理探针')),
          body: const _ProbeBody(),
        ),
      );
}

class _ProbeBody extends StatefulWidget {
  const _ProbeBody();

  @override
  State<_ProbeBody> createState() => _ProbeBodyState();
}

class _ProbeBodyState extends State<_ProbeBody> {
  final List<String> _lines = [];

  void _log(String s) {
    debugPrint('[PROBE] $s');
    if (mounted) setState(() => _lines.add(s));
  }

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    await _asr();
    await _tts();
    _log('DONE');
  }

  Future<void> _asr() async {
    final engine = OnnxAsrEngine();
    try {
      final dir = await _modelDir(_pkgId);
      if (dir == null) {
        _log('ASR FAIL 找不到模型目录（私有 support 与外部私有都没有）');
        return;
      }
      _log('ASR dir $dir');
      final sw = Stopwatch()..start();
      await engine.ensureLoaded(dir);
      _log('ASR load ${sw.elapsedMilliseconds}ms');
      for (final f in ['probe_zh.wav', 'probe_en.wav']) {
        final d = await WavData.readFile('$_wavDir/$f');
        sw.reset();
        var n = 0;
        final r = await engine.transcribe(
          d.pcm,
          onPartial: (text, tok) {
            // 流式出字：记录每次回调的时刻，用来判断「第一个字多久出现」。
            n++;
            if (n <= 3 || n % 5 == 0) {
              _log('  partial #$n ${sw.elapsedMilliseconds}ms tok=$tok "$text"');
            }
          },
        );
        final audioS = (d.pcm.length / 16000).toStringAsFixed(2);
        _log('ASR $f ${r.elapsed.inMilliseconds}ms/${r.tokens}tok partials=$n '
            'audio=${audioS}s x${(r.elapsed.inMilliseconds / 1000 / (d.pcm.length / 16000)).toStringAsFixed(2)}');
        _log('   ${r.text}');
      }
    } catch (e) {
      _log('ASR FAIL $e');
    } finally {
      await engine.dispose();
    }
  }

  /// 中文播报（MOSS-TTS-Nano）。非中文语种的引擎还没接入，探针只测中文。
  ///
  /// 每句落一个 WAV 到 `wav/out_<i>.wav`，并打印 prefill / decode / codec 三段
  /// 耗时 —— 真机上判断「能不能用」靠 RTF，不靠听感。
  Future<void> _tts() async {
    final engine = MossTtsEngine();
    try {
      final sw = Stopwatch()..start();
      if (!await engine.ensureLoaded()) {
        _log('TTS SKIP MOSS 未安装 / 建会话失败');
        return;
      }
      _log('TTS load ${sw.elapsedMilliseconds}ms');

      var i = 0;
      for (final text in _ttsTexts) {
        sw.reset();
        final pcm = await engine.synthesize(text);
        if (pcm == null || pcm.isEmpty) {
          _log('[$i] synth 失败');
          continue;
        }
        final wall = sw.elapsedMilliseconds;
        final audioMs = pcm.duration.inMilliseconds;
        final file = File('$_wavDir/out_$i.wav');
        await file.writeAsBytes(PcmUtils.toWav(
          PcmUtils.normalizeForPlayback(pcm.samples),
          sampleRate: pcm.sampleRate,
        ));
        _log('[$i] ${wall}ms -> audio=${audioMs}ms '
            'rtf=${audioMs == 0 ? 'n/a' : (wall / audioMs).toStringAsFixed(2)} '
            'prefill=${pcm.prefillMs} decode=${pcm.decodeMs} codec=${pcm.codecMs} '
            'frames=${pcm.frames}  ${file.path}');
        i++;
      }
    } catch (e, st) {
      _log('TTS FAIL $e');
      debugPrint('[PROBE] $st');
    } finally {
      await engine.dispose();
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(12),
        children: [
          for (final l in _lines)
            Text(l, style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        ],
      );
}
