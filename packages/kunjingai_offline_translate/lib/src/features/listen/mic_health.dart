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
  ///
  /// [limit] 可以临时收紧判据（12-14）：播报结束后的几秒是**最可能被掐掉输入**
  /// 的窗口（音频路由要从播报切回录音），那时还按 3 秒判死，用户已经白丢一句
  /// 话的开头。播报刚结束就传 1.5 秒，把这个窗口的恢复延迟压回去。
  /// 调用方负责只在安全窗口里传它 —— 长 [silenceLimit] 兜的是「系统调度抖动」，
  /// 而解码占住主 isolate 那种情况由 [stalled] 单独处理，不靠这个放宽。
  bool isDead(DateTime? lastPcmAt, DateTime now, {Duration? limit}) {
    if (lastPcmAt == null) return false;
    return now.difference(lastPcmAt) >= (limit ?? silenceLimit);
  }

  /// 探测窗口里时间戳有没有前进。
  ///
  /// `resume()` 返回成功不代表真有音频：流已经死掉时插件不会抛，只是继续沉默。
  /// 只有「时间戳有没有前进」能区分。
  /// 用户「暂停再继续」之后彻底没反应，就是因为把 resume 的返回值当成了证据。
  bool advanced(DateTime? before, DateTime? after) =>
      before != null && after != null && after.isAfter(before);

  /// 「首开即断」的判定窗口。
  ///
  /// iOS 上音频会话刚 setActive 完时，插件有时会立刻吐一条 done。正常一句话
  /// 录不到 500 ms 就结束，所以这个窗口不会把「用户说完一句就点停」误判进来。
  static const Duration firstOpenWindow = Duration(milliseconds: 500);

  /// 这条流是不是「刚打开就结束」。
  ///
  /// 与 [isDead] 的区别：那个是「用着用着没了」（要占用重建预算、要弹断开），
  /// 这个是「第一次激活没成」（重开一条就好，不该消耗预算，否则一次正常会话里
  /// 来回切几次页面就能把三次预算耗光）。
  bool diedImmediately(
    DateTime? openedAt,
    DateTime now, {
    Duration window = firstOpenWindow,
  }) {
    if (openedAt == null) return false;
    return now.difference(openedAt) < window;
  }

  /// 定时器比预定时间晚到多少，就认为主 isolate 刚被占住过。
  static const Duration stallGuard = Duration(milliseconds: 600);

  /// 这一跳定时器是否「失准」—— 晚到说明主 isolate 期间没在跑事件循环。
  ///
  /// 为什么重要：ASR 推理是同步的 native 调用，跑在**主 isolate** 上。解码一句
  /// 的 1~3 秒里，PCM 流事件和这个看门狗定时器会一起堵在事件队列里。等解码
  /// 结束，定时器可能先于积压的 PCM 事件被调度 —— 此时 [lastPcmAt] 还是旧的，
  /// 按 3 秒阈值就会把一条好流判死，白 stop/restart 一次，顺手丢掉正在说的
  /// 半句话。所以只要这一跳迟到，就当作「这段时间没观测」，重置时间戳。
  bool stalled(DateTime scheduledFor, DateTime actual) =>
      actual.difference(scheduledFor) > stallGuard;

  /// 恢复正常多久，就可以把之前的失败次数一笔勾销。
  static const Duration forgetAfter = Duration(seconds: 20);

  /// 是否该把历史重建次数清零。
  ///
  /// 没有这条衰减，「一场最多救三次」会变成「终身最多救三次」：长会话里零散的
  /// 几次蓝牙路由抖动累加满额后，任何一次抖动都直接判死，用户看到的就是
  /// 「用着用着突然停在已暂停，点继续也不出字」。
  bool shouldForget(
    int rebuilds,
    DateTime? rebuiltAt,
    DateTime now, {
    Duration after = forgetAfter,
  }) =>
      rebuilds > 0 && rebuiltAt != null && now.difference(rebuiltAt) >= after;

  /// 还能不能再自动重建。
  bool canRebuild(int rebuilds) => rebuilds < maxRebuilds;
}
