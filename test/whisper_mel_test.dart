import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/whisper_mel.dart';

/// mel 前端与 Python 参考实现的数值对齐。
///
/// 基准由 Python 的 Whisper 同款实现（slaney mel + log10 + clamp + (x+4)/4）
/// 对同一段合成信号算出。允许 1e-3 的浮点误差：Dart 的 FFT 与 numpy 在
/// 舍入上有微小差异，但不能有结构性偏差（错 filterbank 会差到 1e-1 量级）。
void main() {
  const base = r'D:/AI/project/lixianFy APP/.tmp_shots';
  test('mel 与 Python 参考实现数值一致', () {
    final raw = File('$base/mel_input.f32').readAsBytesSync();
    final pcm = Float32List.sublistView(raw);
    final ref = jsonDecode(File('$base/mel_ref.json').readAsStringSync()) as Map<String, dynamic>;

    final mel = WhisperMel().compute(pcm);
    expect(mel.length, WhisperMel.nMels * WhisperMel.maxFrames);

    for (final p in (ref['points'] as List)) {
      final r = p[0] as int;
      final c = p[1] as int;
      final want = (p[2] as num).toDouble();
      final got = mel[r * WhisperMel.maxFrames + c];
      expect((got - want).abs(), lessThan(1e-3),
          reason: 'mel[$r,$c] got=$got want=$want');
    }
  });

  // 动态长度版：encoder 的时间维从 3000 帧放开之后，mel 只算真实帧数。
  // 两条底线：帧数必须能被 100 整除（encoder 按 100 帧一个 chunk 切），
  // 且同一段音频「截断算」与「补满 30 秒算」的前几帧要一致，否则模型会漂。
  test('动态 mel：帧数对齐 100，长度自洽', () {
    final raw = File('$base/mel_input.f32').readAsBytesSync();
    final pcm = Float32List.sublistView(raw);
    for (final samples in [3200, 8000, 16000]) {
      final cut = Float32List.sublistView(pcm, 0, samples);
      final r = WhisperMel().computeTrimmed(cut);
      expect(r.frames % 100, 0, reason: '$samples 样本应出 100 的倍数帧');
      expect(r.mel.length, WhisperMel.nMels * r.frames);
      // 归一化后落在 (x+4)/4 的合理区间，不该出现 0（那是没填的初值）
      var zeros = 0;
      for (final v in r.mel) {
        if (v == 0) zeros++;
      }
      expect(zeros, 0, reason: '不应有空帧（未填值的 0）');
    }
  });

  test('动态 mel：与补满 30 秒版的前 N 帧一致', () {
    final raw = File('$base/mel_input.f32').readAsBytesSync();
    final pcm = Float32List.sublistView(raw);
    final full = WhisperMel().compute(pcm); // 30s，3000 帧
    const samples = 16000; // 1 秒（参考数据只有这么长）
    final cut = Float32List.sublistView(pcm, 0, samples);
    final r = WhisperMel().computeTrimmed(cut);
    final avail = 1 + samples ~/ 160;
    var worst = 0.0;
    var worstAt = -1;
    // 末尾 2 帧不比：截断版尾部做的是「镜像反射」，30 秒版那里是真实静音，
    // 本来就该不一样。真机上尾部是真实语音（镜像），差异只落在最后几帧。
    for (var m = 0; m < WhisperMel.nMels; m++) {
      for (var f = 0; f < avail - 2; f++) {
        final a = r.mel[m * r.frames + f];
        final b = full[m * WhisperMel.maxFrames + f];
        final d = (a - b).abs();
        if (d > worst) { worst = d; worstAt = f; }
      }
    }
    expect(worst, lessThan(0.05),
        reason: '截断算与 30 秒版前 ${avail - 2} 帧最大差 $worst（第 $worstAt 帧）');
  });
}
