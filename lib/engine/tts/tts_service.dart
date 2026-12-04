import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'kokoro_tts_engine.dart';
import 'tts_g2p.dart';
import 'zh_g2p.dart';

/// 播报结果：UI 据此决定提示什么，不在这里弹 toast。
enum TtsOutcome {
  /// 合成并开始播放
  playing,

  /// 资源包没下载 / 加载失败
  noModel,

  /// 文本里没有可读内容（比如纯英文，中文音素表覆盖不到）
  unsupported,

  /// 引擎忙（上一句还在合成）
  busy,

  /// 合成或播放抛异常
  failed,
}

/// TTS 的门面：懒加载「资源包 + 音素表 + 播放器」，对外只留 speak / stop。
///
/// 合成在 325MB 的 fp32 主干上跑，中端机一句话约 1~2s，所以调用方要给等待反馈；
/// 这里不做队列——口语场景里新的一句应该打断旧的，而不是排队念完。
class TtsService {
  TtsService._();

  static final TtsService instance = TtsService._();

  static const String _packageId = 'tts.kokoro-82m';

  final KokoroTtsEngine _engine = KokoroTtsEngine();

  /// 播放器**延迟到真的要播时**才建。
  ///
  /// `AudioPlayer()` 一构造就会去 `xyz.luan/audioplayers.global` 通道 init，
  /// 在没有插件的环境（widget / golden 测试）直接抛 MissingPluginException。
  /// 页面现在会预热 TTS，如果构造时就建播放器，连「只是进了一下听译页」的
  /// golden 用例都会挂。
  AudioPlayer? _playerOrNull;
  AudioPlayer get _player => _playerOrNull ??= AudioPlayer();

  bool _ready = false;
  bool _loading = false;
  Object? _lastError;

  /// 正在播报的文本；null 表示没在播。
  ///
  /// UI 靠它做两件事：把对应那条气泡的喇叭换成跳动波形、并**禁掉点击**
  /// （播放中再点是重复播报，用户要的是「点了在播就别让我点了」）。
  /// 用文本本身做标识：气泡本来就是「这一句」，同屏重复的概率极低，
  /// 而按 index 传标识要把状态一路透传到组件里，不值当。
  final ValueNotifier<String?> speaking = ValueNotifier<String?>(null);

  /// 正在**合成**（还没出声）的文本；null 表示没有合成任务。
  ///
  /// 和 [speaking] 分开是因为这两段体验完全不同：325MB fp32 主干上合成一句话
  /// 要 1~2s，这段时间如果按钮毫无变化，用户会判定「点了没反应 / 语音坏了」。
  /// UI 拿它在原位置转一个小圈，出声后再切成波形。
  final ValueNotifier<String?> preparing = ValueNotifier<String?>(null);

  /// 播放结束的兜底定时器（按时长算，不依赖播放器事件）。
  Timer? _endTimer;

  /// 音频会话是否已经配过。
  ///
  /// Android 默认 `USAGE_MEDIA` + `AUDIOFOCUS_GAIN` 本来就能出声，但**录过音之后**
  /// 音频模式有概率留在 `MODE_IN_COMMUNICATION`，媒体流会被路由到听筒/通话流，
  /// 用户听到的就是「点了没反应」。显式声明一次会话配置能把路由拉回来；
  /// iOS 侧同时把 category 设成 playback，避免静音键把播报吃掉。
  bool _ctxApplied = false;

  bool get isReady => _ready;
  bool get isBusy => _engine.isBusy;
  Object? get lastError => _lastError;

  /// 会话配置：把播放通道拉回「媒体 + 系统路由」。
  ///
  /// **只配一次**，播报过程中绝不再动。`setAudioContext` 改的是**进程级**
  /// 音频会话（Android 动 `AudioManager` 焦点，iOS 动 `AVAudioSession` 的
  /// category），重设的瞬间会把正在工作的 `AudioRecord` 打断 —— 同传听译是
  /// 「一边说话一边听译文」，每一句都重设一次，就等于每句都把录音掐掉。
  ///
  /// 加过一版「每句前 `force: true` 重设」，用来解决「音频模式被别的 App 改掉
  /// 后拉不回来」。结果是播报那 2~4 秒完全录不到音，属于修 A 引出 B。
  /// 现在只在 [_play] 两条播放路径都失败时才 force 一次 —— 那时候反正没声音，
  /// 重设不会打断任何正在播的东西，也不会影响录音（那时已经不指望它了）。
  ///
  /// [force] 为 true 时无条件重设，仅供播放失败的兜底使用。
  Future<void> _applyAudioContext({bool force = false}) async {
    if (_ctxApplied && !force) return;
    _ctxApplied = true;
    try {
      await _player.setAudioContext(AudioContext(
        // Android：**不申请音频焦点**（audioFocus: none）。
        //
        // `AudioContextConfig` 的 `duckOthers` 会被翻译成 `gainTransientMayDuck`，
        // 也就是每播一句都向 AudioManager 申请一次瞬时焦点。在同传场景里这次
        // 请求会让系统重新评估选路，正在录的 `AudioRecord` 直接变死流 ——
        // 设备日志里「每说一句就 mic recover 一次」就是它造成的，四句之后把
        // 重建额度耗光，界面停在「已暂停」。
        //
        // 压低别人的音乐只是礼貌，不值得拿录音去换：念译文比 duck 优先。
        android: const AudioContextAndroid(
          audioMode: AndroidAudioMode.normal,
          stayAwake: false,
          contentType: AndroidContentType.speech,
          usageType: AndroidUsageType.media,
          audioFocus: AndroidAudioFocus.none,
        ),
        // iOS 保持原样：同时录 + 放必须用 playAndRecord，`playback` 会让录音失败。
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playAndRecord,
          options: const {AVAudioSessionOptions.duckOthers},
        ),
      ));
    } catch (e) {
      // 配置失败不该让整句播报失败，退回默认会话继续播。
      _lastError = e;
    }
  }

  /// 资源包目录：优先应用私有 support（正式下载落点），回退外部私有（开发期 adb push）。
  Future<Directory> _modelDir() async {
    final support = await getApplicationSupportDirectory();
    final inner = Directory('${support.path}/models/$_packageId');
    if (await File('${inner.path}/kokoro-v1.0.onnx').exists()) return inner;
    final ext = await getExternalStorageDirectory();
    if (ext != null) {
      final dev = Directory('${ext.path}/models/$_packageId');
      if (await File('${dev.path}/kokoro-v1.0.onnx').exists()) return dev;
    }
    return inner;
  }

  Future<bool> ensureReady() async {
    if (_ready) return true;
    if (_loading) return false;
    _loading = true;
    try {
      final dir = await _modelDir();
      if (!await File('${dir.path}/kokoro-v1.0.onnx').exists()) {
        _lastError = 'model missing';
        return false;
      }
      await _engine.ensureLoaded(dir.path);
      // 音素表按语言懒加载：7 张表全读进来要几十 MB 堆，
      // 用户一次只说一种语言，没必要。
      _ready = true;
      return true;
    } catch (e) {
      _lastError = e;
      return false;
    } finally {
      _loading = false;
    }
  }

  /// 按脚本猜语言：假名→ja、天城文→hi、汉字→zh，其余按拉丁系默认 en。
  ///
  /// 拉丁系（en/es/fr/it/pt）光看字形分不出来，这时候要靠调用方传 [lang]
  /// ——听译页知道当前语言对，比猜准得多。
  static String detectLang(String s) {
    var kana = 0, han = 0, deva = 0;
    for (final r in s.runes) {
      if (r >= 0x3040 && r <= 0x30FF) {
        kana++;
      } else if (r >= 0x4E00 && r <= 0x9FFF) {
        han++;
      } else if (r >= 0x900 && r <= 0x97F) {
        deva++;
      }
    }
    if (kana > 0) return 'ja';
    if (deva > 0) return 'hi';
    if (han > 0) return 'zh';
    return 'en';
  }

  /// 播报一段文字。Kokoro 支持 8 种语言（中文走 [ZhG2p]，其余走 [TtsG2p]）。
  ///
  /// [lang] 不传就按脚本猜；拉丁系语言建议由调用方传入（听译页有语言对）。
  /// [voice] 不传就按语言取默认女声——**音色和语言必须匹配**，用中文音色念英文
  /// 只会得到一堆噪音，所以这里不做「跨语言借用音色」。
  Future<TtsOutcome> speak(
    String text, {
    String? lang,
    String? voice,
    double speed = 1.0,
  }) async {
    final content = text.trim();
    if (content.isEmpty) return TtsOutcome.unsupported;
    final l = lang ?? detectLang(content);
    // Kokoro 只有 8 种语言。目标语不在里面时，phonemize 会拿到一张不存在的
    // 音素表 —— 那是「不支持」，不是「合成失败」，文案要能指向用户能做的事。
    if (l != 'zh' && !TtsG2p.languages.contains(l)) return TtsOutcome.unsupported;
    final v = voice ?? TtsG2p.defaultVoice[l] ?? TtsG2p.defaultVoice['zh']!;
    if (_engine.isBusy) return TtsOutcome.busy;
    // 从这里到出声之前，UI 都要显示「合成中」。放在 isBusy 判断之后：
    // 上一句还在合成时直接返回 busy，不该把按钮点亮。
    preparing.value = content;
    try {
      if (!await ensureReady()) return TtsOutcome.noModel;
      _lastError = null;
      await _applyAudioContext();
      final phonemes = l == 'zh'
          ? (await ZhG2p.load()).phonemize(content)
          : (await TtsG2p.load(l)).phonemize(content);
      if (phonemes.isEmpty) return TtsOutcome.unsupported;
      final pcm = await _engine.synthesize(phonemes, voice: v, speed: speed);
      if (pcm.isEmpty) return TtsOutcome.unsupported;
      final wav = KokoroTtsEngine.toWav(pcm);
      await _player.stop();
      _markSilent();
      // **不要**在这里重设音频上下文。`setAudioContext` 是进程级的，
      // 重设的一瞬间会打断正在录的 AudioRecord —— 用户一边说话一边听译文时，
      // 表现就是「播报那几秒完全没录到」。兜底挪进 [_play]：只有真的播不出
      // 来才 force 一次。
      await _play(wav);
      // 播报中：UI 把这条气泡的喇叭换成波形并禁掉点击。
      speaking.value = content;
      // 播放结束靠时长自己算，不依赖 onPlayerComplete —— 上一句被 stop 打断时
      // 那个事件会迟到，正好把下一句的状态清掉，屏幕上就闪一下。
      final ms = pcm.length * 1000 ~/ KokoroTtsEngine.sampleRate;
      _endTimer?.cancel();
      _endTimer = Timer(Duration(milliseconds: ms + 200), _markSilent);
      return TtsOutcome.playing;
    } catch (e) {
      _lastError = e;
      _markSilent();
      return TtsOutcome.failed;
    } finally {
      if (preparing.value == content) preparing.value = null;
    }
  }

  void _markSilent() {
    _endTimer?.cancel();
    _endTimer = null;
    if (speaking.value != null) speaking.value = null;
  }

  /// 先走内存字节，失败再落临时文件重试。
  ///
  /// 少数设备（尤其定制 ROM）的 MediaPlayer 对 `setSourceBytes` 写出的缓存文件
  /// 拿不到读权限，直接抛异常；换成 App 私有目录下的真实文件就正常。
  /// 一个短句的 WAV 只有几百 KB，多一次写盘不影响体感。
  Future<void> _play(Uint8List wav) async {
    try {
      await _player.play(BytesSource(wav));
      return;
    } catch (e) {
      _lastError = e;
    }
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/tts_say.wav');
    await f.writeAsBytes(wav, flush: true);
    try {
      await _player.play(DeviceFileSource(f.path));
    } catch (e) {
      _lastError = e;
      // 两条路都播不出来：多半是音频会话被录音 / 通话 / 别的 App 改掉了。
      // 只有走到这一步才动全局会话 —— 现在反正没有声音，重设不会打断
      // 正在播的东西；这一步也不能再失败一次，所以不 catch。
      await _applyAudioContext(force: true);
      await _player.play(DeviceFileSource(f.path));
    }
  }

  /// 预热：进翻译页就把 325MB 的会话建起来，别等用户点了喇叭才开始转。
  ///
  /// 失败静默 —— 真正点播报时 `speak` 会用同一套判断给出 `noModel` 提示。
  Future<void> warmUp() async {
    try {
      await ensureReady();
    } catch (_) {}
  }

  Future<void> stop() async {
    _markSilent();
    final p = _playerOrNull;
    if (p == null) return;
    await p.stop();
  }

  Future<void> dispose() async {
    _markSilent();
    await _playerOrNull?.dispose();
    _playerOrNull = null;
    _ctxApplied = false;
    await _engine.dispose();
    _ready = false;
  }
}
