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
/// ## iOS
///
/// record 的默认 categoryOptions 里带 `defaultToSpeaker`，它会让播放也从手机
/// 扬声器出（`playAndRecord` 的默认路由是听筒，这个选项把它改成外放）。对
/// 「戴耳机听译文」是反的，所以这里只保留蓝牙相关选项。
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
      IosAudioCategoryOption.allowBluetooth,
      IosAudioCategoryOption.allowBluetoothA2DP,
    ],
  ),
);

/// 听译的文件回退路径（流式录音不可用的机型）：只换编码，蓝牙策略必须一致，
/// 否则同一台机器上「流式能听到、回退路径听不到」。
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
      IosAudioCategoryOption.allowBluetooth,
      IosAudioCategoryOption.allowBluetoothA2DP,
    ],
  ),
);
