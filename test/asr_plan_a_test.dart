import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/asr_rerank.dart';

/// 方案 A（top-K + 可疑位置重解码）纯逻辑。
void main() {
  AsrTopStep step(int token, List<int> ids, List<double> scores) =>
      AsrTopStep(token: token, topIds: ids, topScores: scores);

  group('pickAsrSuspicious', () {
    test('挑 margin 最小且低于阈值的内容 token，候选按 top 排序取 2 个', () {
      final steps = [
        step(10, [10, 11, 12], [-1.0, -1.05, -2.0]), // margin 0.05 可疑
        step(20, [20, 21, 22], [-0.5, -2.0, -3.0]), // margin 1.5 正常
        step(30, [30, 31, 32], [-0.2, -0.3, -4.0]), // margin 0.1
      ];
      final pick = pickAsrSuspicious(steps, marginThreshold: 0.35, maxCandidates: 2);
      expect(pick, isNotNull);
      expect(pick!.index, 0, reason: '0.05 比 0.1 更可疑');
      expect(pick.candidates, [11, 12]);
      expect(pick.margin, closeTo(0.05, 1e-9));
    });

    test('全部 margin 高于阈值 → null（普通句不重解，延迟不变）', () {
      final steps = [
        step(10, [10, 11], [-0.1, -1.5]),
        step(20, [20, 21], [-0.2, -2.0]),
      ];
      expect(pickAsrSuspicious(steps, marginThreshold: 0.35), isNull);
    });

    test('跳过控制 token / >=150000 特殊 token / startIndex 之前', () {
      final steps = [
        step(10, [10, 11], [-0.01, -1.0]), // startIndex 之前，不看
        step(11528, [11528, 11529], [-0.01, -1.0]), // _language，跳过
        step(151645, [151645, 151644], [-0.01, -1.0]), // 特殊 token，跳过
        step(20, [20, 21], [-0.2, -0.25]), // 唯一可用
      ];
      final pick = pickAsrSuspicious(
        steps,
        startIndex: 1,
        marginThreshold: 0.35,
        skipTokens: const {11528},
      );
      expect(pick, isNotNull);
      expect(pick!.index, 3);
      expect(pick.candidates, [21]);
    });

    test('top-K 只有 1 个 / 候选全是特殊 token → 不选该位置', () {
      final steps = [
        step(10, [10], [-0.1]),
        step(20, [20, 151645], [-0.2, -0.25]),
      ];
      expect(pickAsrSuspicious(steps, marginThreshold: 0.35), isNull);
    });
  });

  group('asrLengthAcceptable', () {
    test('允许少量增删，拒绝重复循环式的暴涨（2 → 52）', () {
      expect(asrLengthAcceptable(2, 2), isTrue);
      expect(asrLengthAcceptable(6, 2), isTrue, reason: '短句允许 +4');
      expect(asrLengthAcceptable(7, 2), isFalse);
      expect(asrLengthAcceptable(30, 20), isTrue, reason: '20 + max(4,10) = 30');
      expect(asrLengthAcceptable(31, 20), isFalse);
      expect(asrLengthAcceptable(0, 5), isFalse);
    });
  });

  group('asrIsBetterAlternative', () {
    test('按长度归一化比较，不因短序列占便宜', () {
      // 旧序列 3 个 token 总 -3.0（平均 -1.0）；候选 2 个总 -2.2（平均 -1.1）
      expect(
        asrIsBetterAlternative(altSum: -2.2, altLen: 2, baseSum: -3.0, baseLen: 3),
        isFalse,
      );
      // 候选 3 个总 -2.8（平均 -0.933）> 旧 -3.0（平均 -1.0）
      expect(
        asrIsBetterAlternative(altSum: -2.8, altLen: 3, baseSum: -3.0, baseLen: 3),
        isTrue,
      );
      expect(
        asrIsBetterAlternative(altSum: -10, altLen: 0, baseSum: -3, baseLen: 3),
        isFalse,
      );
    });

    test('minGain 滤掉微弱优势（真机改错例只高 0.003~0.05）', () {
      // 平均分只高 0.02：默认仍采用，加门槛后不选。
      expect(
        asrIsBetterAlternative(altSum: -2.94, altLen: 3, baseSum: -3.0, baseLen: 3),
        isTrue,
      );
      expect(
        asrIsBetterAlternative(
          altSum: -2.94,
          altLen: 3,
          baseSum: -3.0,
          baseLen: 3,
          minGain: 0.05,
        ),
        isFalse,
      );
      // 真改对例《望京水》的均分差 0.086：过门槛。
      expect(
        asrIsBetterAlternative(
          altSum: -1.35,
          altLen: 7,
          baseSum: -1.95,
          baseLen: 7,
          minGain: 0.05,
        ),
        isTrue,
      );
    });
  });

  group('AsrTopStep.logProb', () {
    test('取实际选中 token 的分数（含强制候选非 top1 的情况）', () {
      final s = step(12, [10, 11, 12], [-0.3, -0.4, -0.5]);
      expect(s.logProb, -0.5);
    });
    test('无 top 数据时返回 0（未加载 top-K 图 / 回退）', () {
      expect(step(10, const [], const []).logProb, 0);
    });
  });
}
