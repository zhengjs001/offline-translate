import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'kokoro_tts_engine.dart';
import 'pcm_utils.dart';
import 'supertonic_tts_engine.dart';
import 'tts_router.dart';

/// 播报结果：UI 据此决定提示什么，不在这里弹 toast。
enum TtsOutcome {
  /// 合成并开始播放
  playing,

  /// 资源包没下载 / 加载失败
  noModel,

  /// 文本里没有可读内容，或该语种的引擎还没接入
  unsupported,

  /// 引擎忙（上一句还在合成）
  busy,

  /// 合成或播放抛异常
  failed,

  /// 合成途中被 [TtsService.stop] 打断：结果已作废，不出声。
  /// 原生生成不再支持逐帧中断（见 MeloTtsBridge.synth 的注释），
  /// 所以「停」只能在拿到音频之后按代次丢弃。
  stopped,
}

/// 一次播报请求的身份：念的什么字 + 调用方给的身份标签。
///
/// 为什么不能只用文本标识「哪一条在播」：同传里同一句话连着说两遍很常见
/// （截图里两条一模一样的 "We go to home to eat."），按文本匹配会让**两条
/// 气泡同时变成波形、同时被禁点**，用户看到的就是「两个一起播」。
/// 文本只适合「屏幕上这句话唯一」的场景（文字页、历史卡片的单行播报）。
class TtsUtterance {
  const TtsUtterance(this.text, this.tag);

  /// 实际送去合成的文本。
  final String text;

  /// 调用方给的身份（听译页用气泡 id）。null 表示没给，只能退回按文本匹配。
  final Object? tag;

  @override
  String toString() => 'TtsUtterance($tag, "$text")';
}

/// TTS 的门面：懒加载「中文引擎 + 播放器」，对外只留 speak / stop。
///
/// 引擎分工固定为「按语种自动路由」，用户不选引擎：
/// - `zh` → [KokoroTtsEngine]（Kokoro-82M int8，91 MB，Android only）
/// - 其余 31 种 → [SupertonicTtsEngine]（Supertonic-3，380 MB）
/// - 剩下 27 种 → 不支持
///
/// 合成在端侧跑，一句话几百毫秒到数秒，所以调用方要给等待反馈；
/// 这里不做队列——口语场景里新的一句应该打断旧的，而不是排队念完。
class TtsService {
  TtsService._();

  static final TtsService instance = TtsService._();

  /// 中文引擎（Kokoro-82M int8）。
  ///
  /// 2026-12-05 从 MeloTTS 换过来：MeloTTS 的语音内噪声底（6–8 kHz）比 Kokoro
  /// 高 7 dB，用户反复反馈的「沙沙」就是它，属于模型代差，DSP 调不动。
  /// 详见 [KokoroTtsEngine] 的类注释。
  final KokoroTtsEngine _zh = KokoroTtsEngine();

  /// 多语种引擎（Supertonic-3）。
  final SupertonicTtsEngine _st = SupertonicTtsEngine();

  /// 播放器**延迟到真的要播时**才建。
  ///
  /// `AudioPlayer()` 一构造就会去 `xyz.luan/audioplayers.global` 通道 init，
  /// 在没有插件的环境（widget / golden 测试）直接抛 MissingPluginException。
  /// 页面现在会预热 TTS，如果构造时就建播放器，连「只是进了一下听译页」的
  /// golden 用例都会挂。
  AudioPlayer? _playerOrNull;
  AudioPlayer get _player => _playerOrNull ??= AudioPlayer();

  Object? _lastError;

  /// 正在播报的那一句；null 表示没在播。
  ///
  /// UI 靠它做两件事：把对应那条气泡的喇叭换成跳动波形、并**禁掉点击**
  /// （播放中再点是重复播报，用户要的是「点了在播就别让我点了」）。
  ///
  /// 身份用 [TtsUtterance.tag]（听译页传气泡 id），**不是文本** —— 同传里
  /// 「我们回家吃饭」连着出现两条很平常，按文本匹配会两条一起亮、一起禁点。
  /// 没传 tag 的调用点（文字页、历史卡片）退回按文本比，那里同屏必唯一。
  final ValueNotifier<TtsUtterance?> speaking = ValueNotifier<TtsUtterance?>(null);

  /// 正在**合成**（还没出声）的那一句；null 表示没有合成任务。
  ///
  /// 和 [speaking] 分开是因为这两段体验完全不同：合成一句话要几百毫秒到
  /// 数秒，这段时间如果按钮毫无变化，用户会判定「点了没反应 / 语音坏了」。
  /// UI 拿它在原位置转一个小圈，出声后再切成波形。
  final ValueNotifier<TtsUtterance?> preparing = ValueNotifier<TtsUtterance?>(null);

  /// 这条气泡现在是不是「在播 / 在合成」。
  ///
  /// 只要**任意一侧**带了身份，就只认身份、绝不退回文本 —— 退回就会重现
  /// 「同一句两条一起亮」。只有两边都没给身份（文字页、历史卡片这类同屏必
  /// 唯一的场景）才按文本比。
  static bool matches(
    TtsUtterance? active, {
    required String text,
    Object? tag,
  }) {
    if (active == null) return false;
    if (tag != null || active.tag != null) return identical(active.tag, tag);
    return text.isNotEmpty && active.text == text;
  }


  /// 播放结束的兜底定时器（按时长算，不依赖播放器事件）。
  Timer? _endTimer;

  /// 音频会话是否已经配过。
  ///
  /// Android 默认 `USAGE_MEDIA` + `AUDIOFOCUS_GAIN` 本来就能出声，但**录过音之后**
  /// 音频模式有概率留在 `MODE_IN_COMMUNICATION`，媒体流会被路由到听筒/通话流，
  /// 用户听到的就是「点了没反应」。显式声明一次会话配置能把路由拉回来；
  /// iOS 侧同时把 category 设成 playback，避免静音键把播报吃掉。
  bool _ctxApplied = false;

  bool get isReady => _zh.isLoaded || _st.isLoaded;
  bool get isBusy => _zh.isBusy || _st.isBusy;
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

  /// 播报一段文字。路由见 [ttsRouteFor]，用户不选引擎。
  ///
  /// [lang] 不传就按脚本猜；拉丁系语言建议由调用方传入（听译页有语言对）。
  /// [voice] 只对中文引擎有效，不传就用默认音色。
  /// [speed] 目前没有引擎支持变速，保留签名给后续 Supertonic 用。
  /// 「停」的代次：每次 [speak] 自增，[stop] 也自增。
  /// 合成是异步的，stop 之后仍在跑的那次合成回来时靠它作废，避免
  /// 「按了停又自己响起来」。
  int _gen = 0;

  Future<TtsOutcome> speak(
    String text, {
    String? lang,
    String? voice,
    double speed = 1.0,
    Object? tag,
  }) async {
    final content = text.trim();
    if (content.isEmpty) return TtsOutcome.unsupported;
    final l = lang ?? detectLang(content);
    if (isBusy) return TtsOutcome.busy;

    // 从这里到出声之前，UI 都要显示「合成中」。放在 isBusy 判断之后：
    // 上一句还在合成时直接返回 busy，不该把按钮点亮。
    final utter = TtsUtterance(content, tag);
    preparing.value = utter;
    final gen = ++_gen;
    try {
      switch (ttsRouteFor(l)) {
        case TtsRoute.zh:
          return await _speakViaKokoro(content, tag: tag, voice: voice, gen: gen);
        case TtsRoute.multi:
          return await _speakViaSupertonic(content, l,
              tag: tag, voice: voice, speed: speed, gen: gen);
        case TtsRoute.unsupported:
          return TtsOutcome.unsupported;
      }
    } catch (e) {
      _lastError = e;
      return TtsOutcome.failed;
    } finally {
      // 按「是不是我刚挂上去的那一个」比，不能按文本比：同一句话连着播两次时，
      // 前一次收尾会把后一次刚点亮的转圈态清掉。
      if (identical(preparing.value, utter)) preparing.value = null;
    }
  }

  /// 中文走 Kokoro。
  ///
  /// 没有备用中文引擎了（MeloTTS、MOSS 都已退役），所以这里要把「为什么播不了」
  /// 区分清楚：
  /// - 平台不支持（当前只有 Android 接了 ONNX Runtime 原生库）→ [TtsOutcome.unsupported]
  /// - 机型内存不够 / 包没下 / 建会话失败 → [TtsOutcome.noModel]
  ///
  /// **不做 [PcmUtils.polishVitsVoice]**：那套（压 250 Hz、切 10.5 kHz）是给
  /// MeloTTS 修的 —— 它 `resampling_rate` 只有 22050，11 kHz 以上全是从 22.05k
  /// 上采样留下的镜像。Kokoro 是 24 kHz 原生合成，带宽本来就是 `12 kHz`，
  /// 套上去只会把正常的高频切掉、听感变闷。
  Future<TtsOutcome> _speakViaKokoro(
    String content, {
    Object? tag,
    String? voice,
    required int gen,
  }) async {
    if (!KokoroTtsEngine.isPlatformSupported) return TtsOutcome.unsupported;
    if (!await KokoroTtsEngine.isAvailable()) return TtsOutcome.noModel;
    if (!await _zh.ensureLoaded()) return TtsOutcome.noModel;

    _lastError = null;
    final pcm = await _zh.synthesize(content);
    if (gen != _gen) return TtsOutcome.stopped;
    if (pcm == null || pcm.isEmpty) return TtsOutcome.noModel;
    // 峰值已在引擎里抬到 0.9，这里再走一次 normalize 是幂等的（gain ≤ 1 时原样返回）。
    return _playPcm(pcm.samples, pcm.sampleRate, content, tag: tag);
  }

  /// 其余 31 种走 Supertonic-3。
  ///
  /// [speed] 传 1.0（默认）时按引擎推荐的 1.05 走 —— 1.0 在这里的语义是
  /// 「没指定语速」，不是「精确原速」；调低到 1.05 以下反而会听出拖音。
  Future<TtsOutcome> _speakViaSupertonic(
    String content,
    String lang, {
    Object? tag,
    String? voice,
    double speed = 1.0,
    required int gen,
  }) async {
    if (!await SupertonicTtsEngine.isAvailable()) return TtsOutcome.noModel;
    if (!await _st.ensureLoaded()) return TtsOutcome.noModel;

    _lastError = null;
    final pcm = await _st.synthesize(
      content,
      lang: lang,
      voice: voice ?? SupertonicTtsEngine.defaultVoice,
      speed: speed == 1.0 ? SupertonicTtsEngine.defaultSpeed : speed,
    );
    if (gen != _gen) return TtsOutcome.stopped;
    if (pcm == null || pcm.isEmpty) return TtsOutcome.noModel;
    return _playPcm(pcm.samples, pcm.sampleRate, content, tag: tag);
  }

  /// 两个引擎共用的「归一化 → 滤直流 → 首尾淡变 → 出 WAV → 播放 → 计时复位」。
  ///
  /// 归一化按各自引擎的实测峰值做（Melo 0.13 / Supertonic 0.31~0.41），
  /// 统一抬到 0.9：不归一的话，英文那台听起来比中文轻一截，同一段对话里
  /// 音量忽大忽小比「不够响」更难受。
  Future<TtsOutcome> _playPcm(
    Float32List samples,
    int sampleRate,
    String content, {
    Object? tag,
    double maxGain = 6.0,
  }) async {
    await _applyAudioContext();
    final normalized = PcmUtils.normalizeForPlayback(samples, maxGain: maxGain);
    // 归一化去直流会把首尾静音平移成一条恒定直流（中文实测尾部 1 秒
    // 每个样本都是 −0.059），功放被它偏置着，播放一结束直流突然撤掉
    // 就是收尾那声「噗」。先真正滤掉直流，再在两端做淡变。
    final dcFree = PcmUtils.removeDcOffset(normalized, sampleRate: sampleRate);
    final shaped = PcmUtils.applyEdgeFade(dcFree, sampleRate: sampleRate);
    final wav = PcmUtils.toWav(shaped, sampleRate: sampleRate);
    await _player.stop();
    _markSilent();
    // **不要**在这里重设音频上下文。`setAudioContext` 是进程级的，
    // 重设的一瞬间会打断正在录的 AudioRecord —— 用户一边说话一边听译文时，
    // 表现就是「播报那几秒完全没录到」。兜底挪进 [_play]：只有真的播不出
    // 来才 force 一次。
    await _play(wav);
    // 播报中：UI 把这条气泡的喇叭换成波形并禁掉点击。
    speaking.value = TtsUtterance(content, tag);
    // 播放结束靠时长自己算，不依赖 onPlayerComplete —— 上一句被 stop 打断时
    // 那个事件会迟到，正好把下一句的状态清掉，屏幕上就闪一下。
    final ms = shaped.length * 1000 ~/ sampleRate;
    _endTimer?.cancel();
    _endTimer = Timer(Duration(milliseconds: ms + 200), _markSilent);
    return TtsOutcome.playing;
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

  /// 预热：进翻译页就把当前语种对应的会话建起来，别等用户点喇叭才开始转。
  ///
  /// 只预热**当前语种**那一台。两台同时驻留是 612 MB 权重，虽然门槛定在 6 GB，
  /// 但多数用户一整个会话只用一种语言，没必要为「可能切语种」先付这笔钱。
  /// 真切换时另一台在首次播报里建会话（1~3 s），这段时间 UI 有转圈。
  /// 失败静默，真正点播报时 `speak` 会用同一套判断给出提示。
  Future<void> warmUp({String? lang}) async {
    try {
      switch (ttsRouteFor(lang ?? 'zh')) {
        case TtsRoute.zh:
          if (!KokoroTtsEngine.isPlatformSupported) return;
          if (!await KokoroTtsEngine.isAvailable()) return;
          await _zh.ensureLoaded();
        case TtsRoute.multi:
          if (!await SupertonicTtsEngine.isAvailable()) return;
          await _st.ensureLoaded();
        case TtsRoute.unsupported:
          return;
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    _markSilent();
    // 作废在飞的那次合成：拿到结果也不会播（原生不再逐帧中断）。
    _gen++;
    // 生成循环也要打断：只停播放器的话，模型会继续跑完这句
    // （Kokoro 长句要几秒、Supertonic 还要走完 8 步），下一句点播报
    // 会直接撞 busy。
    if (_zh.isBusy) _zh.cancel();
    if (_st.isBusy) _st.cancel();
    final p = _playerOrNull;
    if (p == null) return;
    await p.stop();
  }

  Future<void> dispose() async {
    _markSilent();
    await _playerOrNull?.dispose();
    _playerOrNull = null;
    _ctxApplied = false;
    await _zh.dispose();
    await _st.dispose();
  }
}
