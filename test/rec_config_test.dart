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

    test('iOS 不强制外放，保留 A2DP', () {
      final ios = kSpeechRecordConfig.iosConfig;
      expect(
        ios.categoryOptions.contains(IosAudioCategoryOption.defaultToSpeaker),
        isFalse,
        reason: 'defaultToSpeaker 会让播报从手机扬声器出，戴耳机反而听不到',
      );
      expect(
        ios.categoryOptions.contains(IosAudioCategoryOption.allowBluetoothA2DP),
        isTrue,
      );
    });

    test('文件回退路径与流式路径的蓝牙策略必须一致', () {
      final stream = kSpeechRecordConfig.androidConfig;
      final file = kSpeechFileRecordConfig.androidConfig;
      expect(file.manageBluetooth, stream.manageBluetooth);
      expect(file.audioManagerMode, stream.audioManagerMode);
      expect(kSpeechFileRecordConfig.encoder, AudioEncoder.wav);
    });

    test('采样率与声道数对齐 ASR（16k 单声道）', () {
      expect(kSpeechRecordConfig.sampleRate, 16000);
      expect(kSpeechRecordConfig.numChannels, 1);
    });
  });
}
