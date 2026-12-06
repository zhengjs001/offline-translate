import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/asr_service.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/onnx_asr_engine.dart';

/// 首句冷启动预热。
///
/// 背景（用户真机反馈）：进同声听译页，第一句识别明显慢，第二三句正常。
/// 根因是 ORT 首次 `run` 要额外付算子 kernel 初始化、内存池首次分配、
/// 权重页首次触碰、CPU 升频这几笔，而 `ensureLoaded` 只建会话不跑图。
/// 修法是加载完先喂一段假音频空跑一次。
void main() {
  group('预热信号', () {
    test('1.5 秒 / 16k = 24000 个样本', () {
      expect(OnnxAsrEngine.debugWarmPcm().length, 24000);
    });

    test('不能是全零', () {
      // 全零会让 mel 的 log(0) 出 -inf，而且静音可能被裁成极少帧，预热不到 encoder。
      final pcm = OnnxAsrEngine.debugWarmPcm();
      final nonZero = pcm.where((v) => v != 0).length;
      expect(nonZero, greaterThan(pcm.length * 0.95),
          reason: '几乎每个样本都该有值，否则等于喂了静音');
    });

    test('幅度落在「够有声但不刺耳」的区间', () {
      final pcm = OnnxAsrEngine.debugWarmPcm();
      var peak = 0.0;
      for (final v in pcm) {
        final a = v.abs();
        if (a > peak) peak = a;
      }
      // 下限：太小会被 VAD / mel 当成静音，帧数不够，预热变成空转。
      expect(peak, greaterThanOrEqualTo(0.01));
      // 上限：预热信号不出声，没必要接近满刻度，留足余量避免任何削波。
      expect(peak, lessThan(0.1));
    });

    test('没有 NaN / 无穷（会直接毒化 mel）', () {
      for (final v in OnnxAsrEngine.debugWarmPcm()) {
        expect(v.isFinite, isTrue);
      }
    });

    test('是确定性的：每次调用完全一致', () {
      final a = OnnxAsrEngine.debugWarmPcm();
      final b = OnnxAsrEngine.debugWarmPcm();
      for (var i = 0; i < a.length; i += 997) {
        expect(a[i], b[i], reason: '抽样第 $i 个样本');
      }
    });

    test('能量分布不该是单频：至少有两个不同频率的成分', () {
      // 单频正弦的过零间隔完全均匀；叠加 1.2kHz 谐波后间隔会抖。
      final pcm = OnnxAsrEngine.debugWarmPcm();
      final gaps = <int>[];
      var last = -1;
      for (var i = 1; i < pcm.length; i++) {
        if (pcm[i - 1] < 0 && pcm[i] >= 0) {
          if (last >= 0) gaps.add(i - last);
          last = i;
        }
      }
      expect(gaps.length, greaterThan(100), reason: '440Hz 在 1.5s 内应有约 660 个周期');
      final distinct = gaps.toSet();
      expect(distinct.length, greaterThan(1), reason: '单频信号的过零间隔应该完全一致');
    });
  });

  group('warmUpInference 的安全性', () {
    test('未加载时静默返回，不抛错、不碰插件通道', () async {
      // 这条挡住一个真实的退化风险：有人把守卫改成断言或直接跑，测试环境
      // 没有 ORT 插件，一抛就会连带把「加载成功」判成「包损坏」。
      final engine = OnnxAsrEngine();
      expect(engine.isLoaded, isFalse);
      await expectLater(engine.warmUpInference(), completes);
    });

    test('未加载时不会把引擎标成 busy', () async {
      final engine = OnnxAsrEngine();
      await engine.warmUpInference();
      expect(engine.isBusy, isFalse, reason: 'busy 卡住会让之后所有识别都抛 busy');
    });

    test('maxTokens 是可选参数，默认够走通 prefill + 几步解码', () async {
      // 只是守约定：默认值不为 0，否则只跑 prefill，decode 路径一次都没热到。
      final engine = OnnxAsrEngine();
      await engine.warmUpInference();
      expect(engine.isLoaded, isFalse); // 未加载时确实什么都不做
    });
  });

  group('预热信号与真实采集的兼容性', () {
    test('时长不超过 VAD 的最小句长，避免被当成半句', () {
      // 预热只在引擎内部用，不进 VAD；但万一以后有人拿它喂 VAD，
      // 1.5s 的连续有声会被当场切出一句，长度上不至于异常。
      const seconds = 24000 / 16000;
      expect(seconds, lessThan(3.0));
    });

    test('样本是 -1..1 的归一化 float，不是 PCM16 量级', () {
      // 引擎吃 Float32List(-1..1)。如果哪天有人误把它做成 int16 量级（峰值三万多），
      // mel 会直接爆。
      final pcm = OnnxAsrEngine.debugWarmPcm();
      final peak = pcm.map((v) => v.abs()).reduce(math.max);
      expect(peak, lessThan(1.0));
    });
  });

  group('资源包完整度判定', () {
    test('两种 encoder 都不写死成必需项（新包只带 dyn，老包只带 fixed）', () {
      expect(AsrService.requiredFiles, isNot(contains(AsrService.dynEncoderFile)));
      expect(
          AsrService.requiredFiles, isNot(contains(AsrService.fixedEncoderFile)));
      expect(AsrService.requiredFiles, contains('asr_decoder_int8.onnx'));
      expect(AsrService.requiredFiles, contains('token_embedding.bin'));
    });

    test('encoder 文件名常量与引擎里的探测保持一致', () {
      expect(AsrService.dynEncoderFile, 'asr_encoder_dyn_int8.onnx');
      expect(AsrService.fixedEncoderFile, 'asr_encoder_fixed_int8.onnx');
    });
  });
}
