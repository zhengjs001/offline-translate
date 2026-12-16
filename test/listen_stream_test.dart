import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/text_utils.dart';
import 'package:kunjingai_offline_translate/src/features/listen/listen_queue.dart';

void main() {
  group('重叠去重 stripRepeatedPrefix', () {
    test('上一句结尾与下一句开头重复的整词被裁掉', () {
      final prev = '我们明天上午九点在会议室开会';
      final next = '会议室开会请带电脑';
      expect(
        TextUtils.stripRepeatedPrefix(prev, next),
        '请带电脑',
        reason: '「会议室开会」被识别了两遍',
      );
    });

    test('只重复两个字也能裁掉', () {
      expect(
        TextUtils.stripRepeatedPrefix('今天天气很好', '很好我们出去吧'),
        '我们出去吧',
      );
    });

    test('没有重复就原样返回', () {
      const next = '请把门关上';
      expect(TextUtils.stripRepeatedPrefix('今天天气很好', next), next);
    });

    test('标点与空格不参与比对，但裁的时候按原串切', () {
      expect(
        TextUtils.stripRepeatedPrefix('我们明天开会。', '开会，记得带电脑'),
        '记得带电脑',
      );
    });

    test('重复不足两个字时不动，避免把「谢谢谢谢」裁坏', () {
      // 只有 1 个字符重复，阈值是 2，所以不该裁
      expect(TextUtils.stripRepeatedPrefix('好的谢', '谢'), '谢');
    });

    test('整句都是重复的会被裁成空串（调用方据此丢弃）', () {
      expect(TextUtils.stripRepeatedPrefix('请带电脑', '请带电脑'), '');
    });

    test('空入参不炸', () {
      expect(TextUtils.stripRepeatedPrefix('', '你好'), '你好');
      expect(TextUtils.stripRepeatedPrefix('你好', ''), '');
    });

    test('英文按词尾/词首匹配且忽略大小写', () {
      expect(
        TextUtils.stripRepeatedPrefix('Please open the door', 'the door is closed'),
        'is closed',
      );
    });

    test('maxLen=3 时真实切点重叠照样能裁', () {
      // 语音页用的就是 3 —— 200ms 重叠音频按正常语速也就 1~2 个字
      expect(
        TextUtils.stripRepeatedPrefix('我们明天开会。', '开会，记得带电脑', maxLen: 3),
        '记得带电脑',
      );
    });

    test('maxLen=3 时用户真的重复一句话不会被裁掉前半句', () {
      // 12-09 19:30:25 真机日志：连着说「你要快速。」「你要快速死，给我！」
      // 第二句被当成切点重叠裁成「死，给我！」—— 上屏凭空少 6 个字。
      // 自然停顿切出来的两段没有音频重叠，所以根本不该走到这里；即便走了，
      // 3 字上限也让「你要快速」这种 4 字巧合匹配不上。
      expect(
        TextUtils.stripRepeatedPrefix('你要快速。', '你要快速死，给我！', maxLen: 3),
        '你要快速死，给我！',
      );
      expect(
        TextUtils.stripRepeatedPrefix('我现在说中文，', '我现在说中文，你说英语。', maxLen: 3),
        '我现在说中文，你说英语。',
      );
    });

    test('maxLen=3 匹配不上的长重复就原样保留', () {
      // 5 字重复物理上不可能是 200ms 重叠（正常语速 1~2 字），所以宁可不裁：
      // 留一处重复用户自己能看懂，裁错了就是句子少一截。
      expect(
        TextUtils.stripRepeatedPrefix('九点在会议室开会', '会议室开会请带电脑', maxLen: 3),
        '会议室开会请带电脑',
      );
    });
  });

  group('队列背压 ListenQueue', () {
    const q = ListenQueue(maxQueued: 2, maxSeconds: 8);

    test('两句以内不丢', () {
      expect(q.dropCount([16000, 32000]), 0);
    });

    test('超过句数上限丢最旧的，只留两句', () {
      // 3 句各 1s：超 maxQueued=2，丢 1 句
      expect(q.dropCount([16000, 16000, 16000]), 1);
      expect(q.dropCount([16000, 16000, 16000, 16000]), 2);
    });

    test('按累计时长兜底：句数没超但总时长超了也丢', () {
      // 2 句但各 6s，合计 12s > 8s → 丢 1 句
      expect(q.dropCount([96000, 96000]), 1);
    });

    test('永远至少保留最新一句', () {
      // 单句 20s（异常长）也不丢光
      expect(q.dropCount([320000]), 0);
      expect(q.dropCount([320000, 320000]), 1);
    });

    test('空队列不丢', () {
      expect(q.dropCount(const []), 0);
    });

    test('默认参数：3 句 / 10 秒', () {
      const d = ListenQueue();
      expect(d.maxQueued, 3);
      expect(d.maxSeconds, 10);
      expect(d.sampleRate, 16000);
    });
  });
}
