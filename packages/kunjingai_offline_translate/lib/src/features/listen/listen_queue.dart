/// 听译识别队列的背压策略。
///
/// 为什么要有它：ASR 是串行的（一次一句、KV 缓存要复用），解码约 0.29s/token，
/// 而用户可以一直说。队列只进不出时延迟会滚雪球 —— 屏幕上的「实时翻译」其实
/// 是几十秒前的自己，而且永远追不上。宁可丢段，也不让延迟发散。
///
/// 抽成纯函数是为了能单测：真正执行丢弃的地方是 ListenPage 的 State，它依赖录音
/// 插件、ASR 会话和一堆平台通道，widget 测试跑不起来。
class ListenQueue {
  const ListenQueue({
    this.maxQueued = 3,
    this.maxSeconds = 10,
    this.sampleRate = 16000,
  });

  /// 最多排队几句（不含正在识别的那一句）。
  final int maxQueued;

  /// 排队音频累计上限（秒）。按「时长」而不是「句数」兜底：句子有长有短，
  /// 6s 一句和 0.8s 一句排 2 句的滞后完全不同。
  final double maxSeconds;

  final int sampleRate;

  /// [segSamples] 是队列里每句的采样点数（队首在前）。
  /// 返回应该从队首丢掉几句 —— 0 表示不用丢，永远至少保留最新一句。
  int dropCount(List<int> segSamples) {
    if (segSamples.length <= 1) return 0;
    var dropped = 0;
    var remaining = segSamples.length;
    var samples = segSamples.fold<int>(0, (a, b) => a + b);

    while (remaining > 1 && remaining > maxQueued) {
      samples -= segSamples[dropped];
      dropped++;
      remaining--;
    }
    while (remaining > 1 && samples / sampleRate > maxSeconds) {
      samples -= segSamples[dropped];
      dropped++;
      remaining--;
    }
    return dropped;
  }
}
