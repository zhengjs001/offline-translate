import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/asr/asr_filter.dart';

/// 复读/重读兜底 `AsrEchoGuard`（12-15 B3 专项）。
///
/// 真机连播两遍的两种失手：
/// - 第一遍被切段拆开，上下文只剩尾段 → 第二遍整句再上屏；
/// - 两遍标点不同（：vs 。）/切点漂移（「楼会议室开会」vs「会议室开会」）。
/// 这层按去标点文本比对最近已上屏的几句，命中就不上屏。
void main() {
  final t0 = DateTime(2026, 12, 15, 9, 55);

  test('同一句标点不同（：vs 。）→ 判复读', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会。', now: t0), isFalse);
    expect(
      g.isEcho('请把这句话翻译成英文。我们明天上午九点在三楼会。',
          now: t0.add(const Duration(seconds: 7))),
      isTrue,
    );
  });

  test('切点漂移的子串重读 → 判复读（「楼会议室开会」/「会议室开会」）', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('楼会议室开会。', now: t0), isFalse);
    expect(
      g.isEcho('会议室开会。', now: t0.add(const Duration(seconds: 8))),
      isTrue,
    );
  });

  test('间隔一次后仍能命中（上一遍是两句、下一遍首句重复第一句）', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会。', now: t0), isFalse);
    expect(g.isEcho('会议室里坐满了人。', now: t0.add(const Duration(seconds: 3))), isFalse);
    expect(
      g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会。',
          now: t0.add(const Duration(seconds: 7))),
      isTrue,
    );
  });

  test('正常的不同句子不误判', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把这句话翻译成英文。', now: t0), isFalse);
    expect(g.isEcho('我们家明天去公园。', now: t0.add(const Duration(seconds: 3))), isFalse);
  });

  test('短应答「对。」连说两声不吞（低于 minDupChars 不比不记）', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('对。', now: t0), isFalse);
    expect(g.isEcho('对。', now: t0.add(const Duration(seconds: 2))), isFalse);
    expect(g.recentCount, 0);
  });

  test('超过窗口（>15 s）不再判复读', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把这句话翻译成英文。', now: t0), isFalse);
    expect(
      g.isEcho('请把这句话翻译成英文。', now: t0.add(const Duration(seconds: 16))),
      isFalse,
    );
  });

  test('8123 实测形态：第一遍整句一次上屏，第二遍拆成「前缀截短 + 尾巴」两段 → 都判复读', () {
    final g = AsrEchoGuard();
    final t1 = t0.add(const Duration(seconds: 6));
    final t2 = t0.add(const Duration(seconds: 10));
    // 第一遍整句（24 字归一化后）
    expect(g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会议室开会。', now: t0), isFalse);
    // 第二遍首段被切短（21 字，少「会议室开」），是整句前缀
    expect(
      g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会。', now: t1),
      isTrue,
    );
    // 第二遍尾段「会议室开会。」是整句的子串
    expect(g.isEcho('会议室开会。', now: t2), isTrue);
  });

  test('新句包含旧句（例如第一遍拆段、第二遍整句）也判复读', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('会议室开会。', now: t0), isFalse);
    expect(
      g.isEcho('请把这句话翻译成英文：我们明天上午九点在三楼会议室开会。',
          now: t0.add(const Duration(seconds: 4))),
      isTrue,
    );
  });

  test('reset 清空记录', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把这句话翻译成英文。', now: t0), isFalse);
    expect(g.recentCount, 1);
    g.reset();
    expect(g.recentCount, 0);
    expect(
      g.isEcho('请把这句话翻译成英文。', now: t0.add(const Duration(seconds: 2))),
      isFalse,
    );
  });

  test('真人续说：短句 + 1 字（「京东半年。」→「京东半年，它。」）不误吞', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('京东半年。', now: t0), isFalse);
    expect(
      g.isEcho('京东半年，它。', now: t0.add(const Duration(seconds: 5))),
      isFalse,
    );
  });

  test('真人续说：长前缀只多 2 字保留，多 3 字按切段复读处理', () {
    final g = AsrEchoGuard();
    expect(g.isEcho('请把文件打印两份。', now: t0), isFalse);
    expect(
      g.isEcho('请把文件打印两份好。', now: t0.add(const Duration(seconds: 4))),
      isFalse,
    );
    // 单独一组：相对最近那条短句多 3 字 → 不再算「只补一两个字」的续说。
    final g2 = AsrEchoGuard();
    expect(g2.isEcho('请把文件打印两份。', now: t0), isFalse);
    expect(
      g2.isEcho('请把文件打印两份好的呀。', now: t0.add(const Duration(seconds: 4))),
      isTrue,
    );
  });

  test('只保留最近 maxRecent 条', () {
    final g = AsrEchoGuard(maxRecent: 2);
    g.isEcho('第一句话内容。', now: t0);
    g.isEcho('第二句话内容。', now: t0);
    g.isEcho('第三句话内容。', now: t0);
    expect(g.recentCount, 2);
    // 第一句已被挤出 → 不判复读
    expect(
      g.isEcho('第一句话内容。', now: t0.add(const Duration(seconds: 2))),
      isFalse,
    );
  });
}
