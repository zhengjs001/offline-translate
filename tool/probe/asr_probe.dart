import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'package:offline_translate/engine/asr/onnx_asr_engine.dart';
import 'package:offline_translate/engine/asr/wav.dart';
import 'package:offline_translate/engine/tts/kokoro_tts_engine.dart';
import 'package:offline_translate/engine/tts/tts_g2p.dart';
import 'package:offline_translate/engine/tts/zh_g2p.dart';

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
const _ttsId = 'tts.kokoro-82m';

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

/// 8 种语言各一句，用来看「多语言合成」在真机上到底出不出音。
/// 中文走 ZhG2p，其余 7 种走 TtsG2p（PC 端预生成的音素表）。
const _langSamples = <String, String>{
  'zh': '欢迎使用离线翻译。',
  'en': 'Hello, nice to meet you.',
  'ja': 'こんにちは、はじめまして。',
  'es': 'Hola, mucho gusto.',
  'fr': 'Bonjour, enchanté.',
  'it': 'Ciao, piacere.',
  'pt': 'Olá, muito prazer.',
  'hi': 'नमस्ते, आपसे मिलकर खुशी हुई।',
};

const _ttsVoice = <String, String>{
  'zh': 'zf_xiaobei',
  'en': 'af_heart',
  'ja': 'jf_alpha',
  'es': 'ef_dora',
  'fr': 'ff_siwis',
  'it': 'if_sara',
  'pt': 'pf_dora',
  'hi': 'hf_alpha',
};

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
    await _ttsMulti();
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

  Future<void> _tts() async {
    final dir = await _modelDir(_ttsId);
    if (dir == null) {
      _log('TTS SKIP 未安装');
      return;
    }
    final tts = KokoroTtsEngine();
    try {
      final sw = Stopwatch()..start();
      await tts.ensureLoaded(dir);
      _log('TTS load ${sw.elapsedMilliseconds}ms');

      final g2p = await ZhG2p.load();
      _log('TTS g2p load done');

      var i = 0;
      for (final text in _ttsTexts) {
        final ph = g2p.phonemize(text);
        _log('[$i] phon: $ph');
        sw.reset();
        final pcm = await tts.synthesize(ph, voice: 'zf_xiaobei');
        final ms = sw.elapsedMilliseconds;
        final secs = pcm.length / KokoroTtsEngine.sampleRate;
        final file = File('$_wavDir/out_$i.wav');
        await file.writeAsBytes(KokoroTtsEngine.toWav(pcm));
        _log('[$i] synth ${ms}ms -> ${secs.toStringAsFixed(2)}s  ${file.path}');
        i++;
      }
    } catch (e, st) {
      _log('TTS FAIL $e');
      debugPrint('[PROBE] $st');
    } finally {
      await tts.dispose();
    }
  }

  /// 8 种语言各合成一句，把 WAV 落在 `wav/lang_<code>.wav`。
  ///
  /// 听不到声音也能判断好坏：看时长（是不是一句话的长度）、RMS（会不会是静音）、
  /// 峰值（会不会削顶）。三种指标都正常基本就等于「念出来了」。
  Future<void> _ttsMulti() async {
    final dir = await _modelDir(_ttsId);
    if (dir == null) {
      _log('MULTI SKIP 未安装 TTS');
      return;
    }
    final tts = KokoroTtsEngine();
    try {
      final sw = Stopwatch()..start();
      await tts.ensureLoaded(dir);
      _log('MULTI load ${sw.elapsedMilliseconds}ms');

      for (final e in _langSamples.entries) {
        final lang = e.key;
        try {
          sw.reset();
          final ph = lang == 'zh'
              ? (await ZhG2p.load()).phonemize(e.value)
              : (await TtsG2p.load(lang)).phonemize(e.value);
          final g2pMs = sw.elapsedMilliseconds;
          if (ph.isEmpty) {
            _log('MULTI $lang FAIL 音素为空');
            continue;
          }
          sw.reset();
          final pcm = await tts.synthesize(ph, voice: _ttsVoice[lang]!);
          final ms = sw.elapsedMilliseconds;
          final secs = pcm.length / KokoroTtsEngine.sampleRate;
          var sum = 0.0, peak = 0.0;
          for (final v in pcm) {
            sum += v * v;
            final a = v.abs();
            if (a > peak) peak = a;
          }
          final rms = pcm.isEmpty ? 0.0 : math.sqrt(sum / pcm.length);
          final f = File('$_wavDir/lang_$lang.wav');
          await f.writeAsBytes(KokoroTtsEngine.toWav(pcm));
          _log('MULTI $lang g2p=${g2pMs}ms synth=${ms}ms '
              '${secs.toStringAsFixed(2)}s rms=${rms.toStringAsFixed(4)} '
              'peak=${peak.toStringAsFixed(2)} ph="$ph"');
        } catch (err) {
          _log('MULTI $lang FAIL $err');
        }
      }
    } catch (e, st) {
      _log('MULTI FAIL $e');
      debugPrint('[PROBE] $st');
    } finally {
      await tts.dispose();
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
