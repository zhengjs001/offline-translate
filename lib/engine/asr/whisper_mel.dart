import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fftea/fftea.dart';

/// Whisper 风格 log-mel 前端。
///
/// Qwen3-ASR 的 `preprocessor_config.json` 声明 `WhisperFeatureExtractor`：
/// `n_fft=400 / hop=160 / feature_size=128 / chunk_length=30`。Dart 侧必须
/// 逐位复刻，否则 encoder 拿到的特征分布漂移，decoder 会退化成重复 token
/// （实测不补音频到 30s 再算 mel 时输出是「骨骨骨骨…」）。
///
/// 输出布局为行优先 `[nMels, maxFrames]`，与 ONNX 输入的 `[1,128,3000]`
/// 只差一个 batch 维，直接当连续 buffer 用。
class WhisperMel {
  static const int sampleRate = 16000;
  static const int nFft = 400;
  static const int hop = 160;
  static const int nMels = 128;
  static const int maxSamples = 480000; // 30s
  static const int maxFrames = 3000;
  static const int nBins = nFft ~/ 2 + 1; // 201

  final Float32List _filters; // [nMels * nBins]
  final STFT _stft;

  WhisperMel._(this._filters, this._stft);

  factory WhisperMel() {
    // torch.hann_window(400) 是 periodic Hann：0.5 - 0.5*cos(2πi/N)
    final win = Float64List(nFft);
    for (var i = 0; i < nFft; i++) {
      win[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / nFft);
    }
    return WhisperMel._(_buildMelFilters(), STFT(nFft, win));
  }

  /// 输入 16k 单声道 PCM（-1..1），输出 [nMels, maxFrames] 行优先。
  Float32List compute(Float32List pcm) {
    // 1) 先把音频补齐/截断到 30s —— 必须在算 mel 之前做。
    //    先算 mel 再补 0 会让静音帧落在归一化后的 0，而真实静音的 mel
    //    应该是 -1 附近，模型会当成「有声音的奇怪帧」。
    final audio = Float64List(maxSamples);
    final n = math.min(pcm.length, maxSamples);
    for (var i = 0; i < n; i++) {
      audio[i] = pcm[i];
    }

    // 2) 左右各 reflect pad 200，等价 torch.stft(center=True, pad_mode='reflect')
    final padded = Float64List(maxSamples + nFft);
    const half = nFft ~/ 2;
    for (var i = 0; i < half; i++) {
      padded[i] = audio[half - i];
    }
    padded.setRange(half, half + maxSamples, audio);
    for (var i = 0; i < half; i++) {
      padded[half + maxSamples + i] = audio[maxSamples - 2 - i];
    }

    // 3) STFT：每帧加窗、400 点 FFT，只取前 201 个 bin 的功率谱
    final out = Float32List(nMels * maxFrames);
    var frame = 0;
    _stft.run(padded, (Float64x2List chunk) {
      if (frame >= maxFrames) return;
      for (var m = 0; m < nMels; m++) {
        var sum = 0.0;
        final off = m * nBins;
        for (var k = 0; k < nBins; k++) {
          final re = chunk[k].x;
          final im = chunk[k].y;
          sum += (re * re + im * im) * _filters[off + k];
        }
        out[m * maxFrames + frame] = sum;
      }
      frame++;
    }, hop);

    // 4) log10 → clamp(max-8) → (x+4)/4，与 Whisper 完全一致
    var maxVal = -1e30;
    for (var i = 0; i < out.length; i++) {
      final v = out[i];
      final l = math.log(v < 1e-10 ? 1e-10 : v) / math.ln10;
      out[i] = l;
      if (l > maxVal) maxVal = l;
    }
    final floor = maxVal - 8.0;
    for (var i = 0; i < out.length; i++) {
      var l = out[i];
      if (l < floor) l = floor;
      out[i] = (l + 4.0) / 4.0;
    }
    return out;
  }

  /// 按**真实音频长度**算 mel，不补到 30 秒。
  ///
  /// 动因：encoder 旧图写死 `mel[1,128,3000]`（30 秒），说 1 秒也要按 30 秒算，
  /// encoder 16.7s + prefill 13.1s 是固定开销。动态图放开时间维后，这里少算的帧
  /// 就是真省下来的时间。
  ///
  /// 三个必须守住的细节：
  /// 1. 归一化的 `max` 只在前 [availFrames] 帧里取 —— 补出来的静音帧不能参与，
  ///    否则和 30 秒版算出来的 max 不同，整段数值会漂；
  /// 2. 补齐的帧要填 `floor`（= max-8），也就是「静音帧归一化后的值」。直接留 0
  ///    会被模型当成一个响度为 0dB 的怪帧；
  /// 3. 帧数必须是 **100 的整数倍** —— encoder 按 100 帧一个 chunk 切块 reshape。
  ({Float32List mel, int frames}) computeTrimmed(Float32List pcm) {
    var n = math.min(pcm.length, maxSamples);
    // 太短的音频（<0.2s）帧数不够一块，按一块算，避免后面 pad 出全静音图。
    const minSamples = 3200;
    if (n < minSamples) n = math.min(minSamples, maxSamples);

    const half = nFft ~/ 2;
    final padded = Float64List(n + nFft);
    for (var i = 0; i < half; i++) {
      padded[i] = pcm[half - i];
    }
    padded.setRange(half, half + n, Float32List.sublistView(pcm, 0, n));
    for (var i = 0; i < half; i++) {
      padded[half + n + i] = pcm[n - 2 - i];
    }

    // center=True 的 STFT 帧数：1 + floor(n / hop)
    final avail = 1 + n ~/ hop;
    var frames = ((avail + 99) ~/ 100) * 100;
    if (frames < 100) frames = 100;
    if (frames > maxFrames) frames = maxFrames;

    final out = Float32List(nMels * frames);
    var frame = 0;
    _stft.run(padded, (Float64x2List chunk) {
      if (frame >= frames) return;
      for (var m = 0; m < nMels; m++) {
        var sum = 0.0;
        final off = m * nBins;
        for (var k = 0; k < nBins; k++) {
          final re = chunk[k].x;
          final im = chunk[k].y;
          sum += (re * re + im * im) * _filters[off + k];
        }
        out[m * frames + frame] = sum;
      }
      frame++;
    }, hop);

    // log10，max 只在前 avail 帧内取
    var maxVal = -1e30;
    for (var m = 0; m < nMels; m++) {
      final base = m * frames;
      for (var f = 0; f < avail && f < frames; f++) {
        final v = out[base + f];
        final l = math.log(v < 1e-10 ? 1e-10 : v) / math.ln10;
        out[base + f] = l;
        if (l > maxVal) maxVal = l;
      }
    }
    final floor = maxVal - 8.0;
    for (var m = 0; m < nMels; m++) {
      final base = m * frames;
      for (var f = 0; f < frames; f++) {
        final raw = f < avail ? out[base + f] : floor; // 补出来的帧按静音处理
        final l = raw < floor ? floor : raw;
        out[base + f] = (l + 4.0) / 4.0;
      }
    }
    return (mel: out, frames: frames);
  }

  static Float32List _buildMelFilters() {
    final fftFreqs = Float64List(nBins);
    for (var i = 0; i < nBins; i++) {
      fftFreqs[i] = i * sampleRate / nFft;
    }
    // Slaney mel 刻度：nMels+2 个三角滤波器端点
    final melF = Float64List(nMels + 2);
    final minMel = _hzToMel(0);
    final maxMel = _hzToMel(sampleRate / 2);
    for (var i = 0; i < nMels + 2; i++) {
      melF[i] = _melToHz(minMel + (maxMel - minMel) * i / (nMels + 1));
    }
    final fdiff = Float64List(nMels + 1);
    for (var i = 0; i < nMels + 1; i++) {
      fdiff[i] = melF[i + 1] - melF[i];
    }

    final w = Float32List(nMels * nBins);
    for (var m = 0; m < nMels; m++) {
      // Slaney 面积归一化，与 librosa.filters.mel(norm='slaney') 一致
      final enorm = 2.0 / (melF[m + 2] - melF[m]);
      for (var k = 0; k < nBins; k++) {
        final lower = -(melF[m] - fftFreqs[k]) / fdiff[m];
        final upper = (melF[m + 2] - fftFreqs[k]) / fdiff[m + 1];
        final v = math.min(lower, upper);
        w[m * nBins + k] = (v > 0 ? v : 0) * enorm;
      }
    }
    return w;
  }

  static double _hzToMel(double f) =>
      f >= 1000 ? 15 + math.log(f / 1000) / math.log(6.4) * 27 : f / (200 / 3);

  static double _melToHz(double m) =>
      m >= 15 ? 1000 * math.exp(math.log(6.4) * (m - 15) / 27) : m * (200 / 3);
}
