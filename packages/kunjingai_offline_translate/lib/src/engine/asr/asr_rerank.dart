/// 方案 A（top-K + 可疑位置重解码）的纯逻辑：挑可疑位置、比较重解结果。
///
/// 与 ORT 推理解耦，方便单测：
/// - 解码每步收集 [AsrTopStep]（当前选中的 token + 图回传的 top-K token/对数概率）；
/// - [pickAsrSuspicious] 找「top1 与 top2 对数概率差 < 阈值」的最可疑内容 token；
/// - 重解后由 [asrIsBetterAlternative] 按长度归一化对数概率决定要不要换。
library;

import 'dart:math' as math;

/// 一步解码的 top-K 信息。
///
/// [topScores] 是 LogSoftmax 后的对数概率，降序；[topIds] 与之对齐。
/// 未加载 top-K 图时两者为空，表示没有方案 A 数据可用。
class AsrTopStep {
  final int token;
  final List<int> topIds;
  final List<double> topScores;

  const AsrTopStep({
    required this.token,
    this.topIds = const <int>[],
    this.topScores = const <double>[],
  });

  /// 本步实际选中 token 的对数概率。
  ///
  /// 贪心路径下它就是 top1；重解路径里被迫选中的候选来自原贪心步的 top-K，
  /// 所以也能在 [topIds] 里找到。找不到（无 top-K 数据 / 意外 token）时退回
  /// top1 分数，保证分数不会因缺项变成 NaN 或 -inf。
  double get logProb {
    if (topScores.isEmpty) return 0;
    final at = topIds.indexOf(token);
    if (at >= 0 && at < topScores.length) return topScores[at];
    return topScores.first;
  }
}

/// 可疑位置及要补跑的替代候选（不含当前已选中的 top1）。
class AsrSuspiciousPick {
  /// 在生成 token 序列里的下标（0 起，与 `outIds` / `steps` 对齐）。
  final int index;

  /// 按 top 排序的替代候选 token（可能为空）。
  final List<int> candidates;

  /// top1 - top2 的对数概率差；越小越可疑。
  final double margin;

  const AsrSuspiciousPick({
    required this.index,
    required this.candidates,
    required this.margin,
  });
}

/// 找出最可疑的一个位置：`margin < marginThreshold` 中 margin 最小者。
///
/// 只从 [startIndex] 之后找（跳过 `language X<asr_text>` 等控制前缀），跳过
/// [skipTokens] 与 >=150000 的特殊 token；top-K 不足 2 个或没有可用替代候选
/// 的位置直接忽略。返回 null 表示整句没有值得重解的位置。
AsrSuspiciousPick? pickAsrSuspicious(
  List<AsrTopStep> steps, {
  double marginThreshold = 0.35,
  int maxCandidates = 2,
  int startIndex = 0,
  Set<int> skipTokens = const <int>{},
}) {
  AsrSuspiciousPick? best;
  for (var i = startIndex.clamp(0, steps.length); i < steps.length; i++) {
    final s = steps[i];
    if (s.token >= 150000 || skipTokens.contains(s.token)) continue;
    if (s.topIds.length < 2 || s.topScores.length < 2) continue;
    final margin = s.topScores[0] - s.topScores[1];
    if (margin >= marginThreshold) continue;
    if (best != null && margin >= best.margin) continue;

    final cands = <int>[];
    for (var k = 1; k < s.topIds.length && cands.length < maxCandidates; k++) {
      final id = s.topIds[k];
      if (id == s.token || id >= 150000 || skipTokens.contains(id)) continue;
      cands.add(id);
    }
    if (cands.isEmpty) continue;
    best = AsrSuspiciousPick(index: i, candidates: cands, margin: margin);
  }
  return best;
}

/// 重解后的长度是否「像同一句话」。
///
/// 强制换一个低 margin 候选时，模型偶尔会滑进高置信重复循环（自回归常见），
/// 这种序列每个 token 的对数概率都接近 0，按平均分反而会「赢」过正常短句
/// （12-16 真机 0.8s 噪声段就出现 base 2 token → alt 52 token）。
/// 因此先卡长度：允许少量增删，但最多多出 `max(4, baseLen/2)` 个 token。
bool asrLengthAcceptable(int altLen, int baseLen) {
  if (altLen <= 0) return false;
  if (baseLen <= 0) return true;
  return altLen <= baseLen + math.max(4, baseLen ~/ 2);
}

/// 替代路径是否严格比当前路径好：比较**平均**对数概率（长度归一化），避免
/// 短序列因为少几个负项就天然占优。
///
/// 空序列不选；[minGain] 预留一点余量给阈值调参。长度先过 [asrLengthAcceptable]。
bool asrIsBetterAlternative({
  required double altSum,
  required int altLen,
  required double baseSum,
  required int baseLen,
  double minGain = 0.0,
}) {
  if (altLen <= 0) return false;
  if (baseLen <= 0) return true;
  final altAvg = altSum / altLen;
  final baseAvg = baseSum / baseLen;
  return altAvg > baseAvg + minGain;
}
