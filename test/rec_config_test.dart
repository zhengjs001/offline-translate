import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

import 'package:kunjingai_offline_translate/src/core/rec_config.dart';

/// 这三条是「戴耳机听不到译文补充」的回归线：录音配置一旦被改回默认值，
/// record 会重新去抢蓝牙 SCO，A2DP 被挂起，播报就从手机扬声器出去。
void main() {
  group('语音录音配置', () {
    test('不抢蓝牙 SCO（否则 A2DP 挂起，耳机听不到播报）', () {
      final a = kSpeechRecordConfig.androidConfig;
      expect(a.manageBluetooth, isFalse);
    });

    test('不把系统音频模式切进通话态', () {
      final a = kSpeechRecordConfig.androidConfig;
      expect(a.audioManagerMode, AudioManagerMode.modeNormal);
    });

    test('听译的 iOS 配置不强制外放（否则戴耳机听不到译文）', () {
      final ios = kSpeechRecordConfig.iosConfig;
      expect(
        ios.categoryOptions.contains(IosAudioCategoryOption.defaultToSpeaker),
        isFalse,
        reason: 'defaultToSpeaker 是强制覆盖：即使插着耳机也把音频路由到内置扬声器'
            '（Apple: always routed to the speaker … even when headphones are in use），'
            '同传「戴耳机听译文」会变成耳机里没声音',
      );
      expect(
        ios.categoryOptions.contains(IosAudioCategoryOption.allowBluetoothA2DP),
        isTrue,
      );
    });

    test('面对面强制外放（两人对一台手机，对面要听见）', () {
      final ios = kFaceRecordConfig.iosConfig;
      expect(
        ios.categoryOptions.contains(IosAudioCategoryOption.defaultToSpeaker),
        isTrue,
        reason: 'playAndRecord 默认输出是听筒，不外放等于对面听不到译文',
      );
    });

    test('面对面与听译的 iOS 配置只差 defaultToSpeaker', () {
      // 防止两份配置各自漂移：改采样率 / 蓝牙策略时漏一处，症状是「换个页面
      // 声音就没了」，很难查到是配置分叉造成的。
      final speech = kSpeechRecordConfig.iosConfig.categoryOptions.toSet();
      final face = kFaceRecordConfig.iosConfig.categoryOptions.toSet();
      expect(
        face.difference(speech),
        {IosAudioCategoryOption.defaultToSpeaker},
        reason: '面对面只应多出 defaultToSpeaker',
      );
      expect(speech.difference(face), isEmpty, reason: '听译不应有面对面专属选项');
      expect(kFaceRecordConfig.sampleRate, kSpeechRecordConfig.sampleRate);
      expect(kFaceRecordConfig.numChannels, kSpeechRecordConfig.numChannels);
      expect(kFaceRecordConfig.encoder, kSpeechRecordConfig.encoder);
    });

    test('文件回退路径与流式路径的蓝牙策略必须一致', () {
      final stream = kSpeechRecordConfig.androidConfig;
      final file = kSpeechFileRecordConfig.androidConfig;
      expect(file.manageBluetooth, stream.manageBluetooth);
      expect(file.audioManagerMode, stream.audioManagerMode);
      expect(kSpeechFileRecordConfig.encoder, AudioEncoder.wav);
      // 文件回退只换编码，iOS 路由策略也得跟着流式走。
      expect(
        kSpeechFileRecordConfig.iosConfig.categoryOptions.toSet(),
        kSpeechRecordConfig.iosConfig.categoryOptions.toSet(),
      );
    });

    test('采样率与声道数对齐 ASR（16k 单声道）', () {
      expect(kSpeechRecordConfig.sampleRate, 16000);
      expect(kSpeechRecordConfig.numChannels, 1);
    });

    test('三份 iOS 配置都不许开 allowBluetooth（会把录音路由到蓝牙麦）', () {
      // 这是「戴蓝牙耳机时说话完全不出字」的根因：allowBluetooth 不只管输出，
      // 它让 iOS 可以把**输入**路由到 HFP 麦克风。耳机放回充电盒、手机还没断开
      // 时，HFP 输入是一条空通道 —— 不报错，只给全零的样本。日志表现为
      // `帧=500 峰值=0.003 语音帧=0`：流每帧都在推，内容全是静音。
      // 只留 allowBluetoothA2DP（纯输出），录音就固定走机身麦或有线耳机麦。
      for (final cfg in {
        'kSpeechRecordConfig': kSpeechRecordConfig,
        'kFaceRecordConfig': kFaceRecordConfig,
        'kSpeechFileRecordConfig': kSpeechFileRecordConfig,
      }.entries) {
        expect(
          cfg.value.iosConfig!.categoryOptions
              .contains(IosAudioCategoryOption.allowBluetooth),
          isFalse,
          reason: '${cfg.key} 开了 allowBluetooth：戴蓝牙耳机时会录到全零音频',
        );
      }
    });
  });
}
