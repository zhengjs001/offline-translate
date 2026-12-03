import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import '../../core/l10n/app_strings.dart';
import '../shared/proto_icon.dart';
import 'listen_controls.dart';

/// 同声听译底部的控制条：计时行 + 大圆按钮 + 主文案 + 辅助提示。
///
/// 拆成独立 widget（而不是 State 里的一个方法）是为了能单测「按钮位置」：
/// 三个状态下按钮必须钉在同一个坐标。之前的写法是「有内容才渲染」——
/// 待机时没有计时行，录音中凭空多出 22+14px，整个 Column 长高、按钮被顶上去，
/// 用户刚按过的按钮跑了位，下一次就可能点空。
///
/// 现在四个槽位高度全部写死，空内容也占位，总高恒为 [totalHeight]。
class ListenRecordBar extends StatelessWidget {
  /// idle / recording / paused
  final String state;

  /// 本次收音时长（秒）。暂停后不再增长。
  final int seconds;

  /// 还在排队识别的句数。
  final int queued;

  /// 待机时按钮下方的文案键 —— ASR 可用性判断由调用方给，
  /// 不属于按钮状态机本身。
  final String idleLabelKey;

  /// 正在等识别队列排空：按钮置灰且不可点。
  final bool saving;

  final VoidCallback onTap;

  const ListenRecordBar({
    super.key,
    required this.state,
    required this.seconds,
    required this.idleLabelKey,
    required this.onTap,
    this.queued = 0,
    this.saving = false,
  });

  /// 按钮尺寸与槽位高度。
  ///
  /// 这几个数字就是「按钮不跑位」的全部依据：任何一个跟着状态变，按钮就会
  /// 上下跳。改样式时只改这里，[totalHeight] 会自动跟着变。
  static const double buttonSize = 64;
  static const double timerSlot = 22;
  static const double timerGap = 14;
  static const double labelGap = 10;
  static const double labelSlot = 18;
  static const double hintGap = 5;
  static const double hintSlot = 15;
  static const double padTop = 20;
  static const double padBottom = 28;

  static const double totalHeight = padTop +
      timerSlot +
      timerGap +
      buttonSize +
      labelGap +
      labelSlot +
      hintGap +
      hintSlot +
      padBottom;

  /// 按钮的 key：单测靠它取矩形，比较三个状态下是否重合。
  static const micKey = ValueKey('listen-mic');

  String _fmt(int s) {
    final m = (s ~/ 60).toString().padLeft(2, '0');
    final sec = (s % 60).toString().padLeft(2, '0');
    return '$m:$sec';
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    final recording = state == 'recording';
    final ctl = listenControl(state, idleLabelKey: idleLabelKey);
    // 待机时的文案是 ASR 可用性提示，按原型的 11px 小字走；
    // 录音中/暂停时它就是按钮语义本身，要能一眼读到。
    final labelSize = ctl.showTimer ? 13.0 : 11.0;
    final labelColor = ctl.showTimer ? p.t1 : p.t3;

    // 辅助提示：队列里还有句子在识别时优先报进度，否则录音中提示「停顿即出字」。
    final hint = queued > 0
        ? context.t('listen.recognizingN', {'n': '$queued'})
        : (recording ? context.t('listen.liveHint') : '');

    return Padding(
      padding: const EdgeInsets.only(top: padTop, bottom: padBottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 槽位 1：计时。待机时留空，但高度照占。
          SizedBox(
            height: timerSlot,
            child: !ctl.showTimer
                ? null
                : Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // 录音中红点，暂停时换灰点 —— 计时停着，一眼看出停了。
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: recording ? Tokens.danger : p.t3,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        _fmt(seconds),
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, fontFamily: 'monospace'),
                      ),
                    ],
                  ),
          ),
          const SizedBox(height: timerGap),
          // 槽位 2：大圆按钮。三个状态都在同一个位置，只换图标。
          GestureDetector(
            key: micKey,
            onTap: saving ? null : onTap,
            child: Container(
              width: buttonSize,
              height: buttonSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: saving ? p.t3 : p.accent,
                boxShadow: [
                  BoxShadow(color: p.accent.withValues(alpha: 0.5), blurRadius: 18, offset: const Offset(0, 8)),
                ],
              ),
              // 三角比话筒视觉上小一圈，单独放大到 30 才和另外两个图标等重。
              child: Center(
                child: ProtoIconWidget(ctl.icon, size: ctl.icon == 'play' ? 30 : 26, color: Colors.white),
              ),
            ),
          ),
          const SizedBox(height: labelGap),
          // 槽位 3：按钮语义。单行截断 —— ASR 不可用那类提示最长 26 字，
          // 在 13px 下也放得下一行，不会真的被省略。
          SizedBox(
            height: labelSlot,
            child: Center(
              child: Text(
                context.t(ctl.labelKey),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: labelSize, color: saving ? p.t3 : labelColor),
              ),
            ),
          ),
          const SizedBox(height: hintGap),
          // 槽位 4：辅助提示。空字符串也占位。
          SizedBox(
            height: hintSlot,
            child: Center(
              child: Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: p.t3),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
