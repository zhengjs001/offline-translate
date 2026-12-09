import 'package:record/record.dart';

/// 全工程统一的录音配置。
///
/// 为什么要集中一份：三处录音（听译流式、听译文件回退、面对面）各写一遍
/// `RecordConfig` 之后，改一处忘两处，症状还特别难查 —— 都是「声音该出来却没
/// 出来」，跟录音本身看起来毫无关系。
///
/// ## 为什么 `manageBluetooth: false`
///
/// record 的这个开关默认是 **true**，意思是「录音开始前主动把蓝牙耳机切到
/// SCO（通话）通道」。代价是 A2DP 会被挂起：
///
/// * 耳机进入 HFP 单声道通话模式，媒体播放拿不到 A2DP 通道；
/// * 各家 ROM 的降级行为还不一样 —— 有的把媒体流丢回手机扬声器（用户戴着
///   耳机却听不到，以为播报坏了），有的直接静音。
///
/// 同声传译的真实形态是「手机放桌上录对方说话、自己戴耳机听译文」，录和播
/// 本来就该走不同通道。所以这里明确放弃耳机麦克风，改用手机麦，保住耳机播
/// 放。真要用户自己的声音进耳机麦，那是通话场景，不该走这条路。
///
/// ## iOS：**不能**加 `defaultToSpeaker`（听译）
///
/// 直觉上「`playAndRecord` 默认走听筒，加上它才能外放」是对的，但对听译是反的。
/// Apple 官方文档写得很硬：
///
/// > audio is **always** routed to the speaker rather than the receiver,
/// > **even when other accessories, such as headphones and wireless Bluetooth
/// > headphones, are in use**. When using this option, the system doesn't honor
/// > user gestures … the route remains to the built-in mic and speaker.
///
/// 也就是说它是个**强制覆盖**，不是「没有其他路由时兜底」。加上它，用户戴着
/// 蓝牙耳机听同传，译文也从手机扬声器外放、耳机里一片安静 —— 同传的主场景
/// （手机放桌上录对方、自己戴耳机听译文）直接废掉。
///
/// 面对面场景相反，那里必须外放，所以单独用 [kFaceRecordConfig]。
///
/// ## iOS：**不能**给 `allowBluetooth`（只给 `allowBluetoothA2DP`）
///
/// 这两个选项名字像、作用完全不同，混淆的代价是「录音拿到全零」：
///
/// * `allowBluetoothA2DP` —— **只影响输出**，让耳机的立体声通道可用（听译文）。
/// * `allowBluetooth` —— 允许 **HFP/BLE-HFP**，也就是**输入**。加上它，iOS 会
///   把录音路由到蓝牙耳机麦克风。
///
/// 蓝牙耳机一旦是「连着、但听筒/麦克风不在可用态」（最常见：耳机已经放回
/// 充电盒，手机还没断开），HFP 输入就是一条空通道 —— iOS 不会报错，只会
/// 一直给你长度为 0 的样本。真机日志里正是这样：`帧=500 峰值=0.003 语音帧=0`，
/// 流每一帧都在推，内容全是静音；界面显示在录，看门狗也不报（时间戳一直在动）。
/// 用户说话一个字都进不来，而且过一会儿又自己好了（耳机真的断开时）。
///
/// 听译的主场景本来就是「手机放桌上录对方说话、自己戴耳机听译文」，录音该走
/// 手机麦。所以这里只要 A2DP 输出，输入一律留给机身麦克风或**有线**耳机
/// （`AVAudioSessionPortHeadsetMic`，不受该选项影响）。
///
/// 副作用：戴蓝牙耳机时，耳机麦不会被使用。这是想要的 —— HFP 是 8/16 kHz
/// 单声道窄带，本来就不该喂给 ASR。
const RecordConfig kSpeechRecordConfig = RecordConfig(
  encoder: AudioEncoder.pcm16bits,
  sampleRate: 16000,
  numChannels: 1,
  androidConfig: AndroidRecordConfig(
    manageBluetooth: false,
    // 不切 MODE_IN_COMMUNICATION：一旦切过去，媒体流会被当成通话音频路由，
    // 播报的音量和通道都会变得不可预期。
    audioManagerMode: AudioManagerMode.modeNormal,
  ),
  iosConfig: IosRecordConfig(
    categoryOptions: [
      IosAudioCategoryOption.allowBluetoothA2DP,
    ],
  ),
);

/// 面对面翻译专用：与 [kSpeechRecordConfig] 唯一的差别是**强制外放**。
///
/// 为什么这里必须加 `defaultToSpeaker`：面对面是两个人对着同一台手机，
/// 译文得让对面听见。`playAndRecord` 的默认输出是听筒（贴耳朵那个小喇叭），
/// 不外放等于只有持机的人能听到一点漏音。
///
/// 这里也就接受了它的副作用 ——「即使插着耳机也强制走扬声器」在面对面场景是
/// **想要的**：这个模式本就不该戴耳机用（戴了对面听不见）。
///
/// 反过来，[kSpeechRecordConfig] 绝不能用这份配置，原因见上面的注释。
const RecordConfig kFaceRecordConfig = RecordConfig(
  encoder: AudioEncoder.pcm16bits,
  sampleRate: 16000,
  numChannels: 1,
  androidConfig: AndroidRecordConfig(
    manageBluetooth: false,
    audioManagerMode: AudioManagerMode.modeNormal,
  ),
  iosConfig: IosRecordConfig(
    categoryOptions: [
      IosAudioCategoryOption.defaultToSpeaker,
      IosAudioCategoryOption.allowBluetoothA2DP,
    ],
  ),
);

/// 听译的文件回退路径（流式录音不可用的机型）：只换编码，蓝牙与路由策略
/// 必须与 [kSpeechRecordConfig] 一致，否则同一台机器上「流式能听到、回退路径听不到」。
const RecordConfig kSpeechFileRecordConfig = RecordConfig(
  encoder: AudioEncoder.wav,
  sampleRate: 16000,
  numChannels: 1,
  androidConfig: AndroidRecordConfig(
    manageBluetooth: false,
    audioManagerMode: AudioManagerMode.modeNormal,
  ),
  iosConfig: IosRecordConfig(
    categoryOptions: [
      IosAudioCategoryOption.allowBluetoothA2DP,
    ],
  ),
);
