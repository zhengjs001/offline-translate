/// 录音流的健康判断。
///
/// 为什么单独抽出来：`AudioRecord` 因为蓝牙路由切换变成 DEAD_OBJECT 时，
/// `record` 插件**不抛错也不结束流**，只是永远不再推数据；而录音状态、计时器
/// 都还在跑，界面看起来完全正常。唯一能发现问题的信号就是「多久没收到 PCM」。
///
/// 真正执行重建的 ListenPage 依赖插件、ASR 会话和一堆平台通道，widget 测试
/// 跑不起来，所以把三个判据做成纯函数，单独测。
class MicHealth {
  const MicHealth({
    this.silenceLimit = const Duration(seconds: 3),
    this.maxRebuilds = 3,
  });

  /// 多久没有 PCM 就判定流已死。
  ///
  /// 录音插件是 20~100ms 一块地推，正常情况下一秒内必有多块；取 3 秒是给
  /// 系统调度抖动和蓝牙路由切换留余量，又不会让用户白等太久。
  final Duration silenceLimit;

  /// 一场录音里最多自动重建几次流。再多就明说断开，不无限重连烧电。
  final int maxRebuilds;

  /// 超过 [silenceLimit] 没有任何数据 → 流已死。
  ///
  /// [lastPcmAt] 为空表示还没收到过第一块数据：刚开流的一瞬间正是这个状态，
  /// 不能当成死流，否则每次开始录音都会立刻触发一次没必要的重建。
  bool isDead(DateTime? lastPcmAt, DateTime now) {
    if (lastPcmAt == null) return false;
    return now.difference(lastPcmAt) >= silenceLimit;
  }

  /// 探测窗口里时间戳有没有前进。
  ///
  /// `resume()` 返回成功不代表真有音频：流已经死掉时插件不会抛，只是继续沉默。
  /// 用户「暂停再继续」之后彻底没反应，就是因为把 resume 的返回值当成了证据。
  bool advanced(DateTime? before, DateTime? after) =>
      before != null && after != null && after.isAfter(before);

  /// 还能不能再自动重建。
  bool canRebuild(int rebuilds) => rebuilds < maxRebuilds;
}
