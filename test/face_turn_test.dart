import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/features/face/face_turn.dart';

/// 面对面最容易错的是「谁在说 → 说哪种语言 → 译成哪种 → 落哪一侧」，
/// 这一层是纯函数，先把它钉死，别等真机上一句译反了才发现。
void main() {
  group('一轮的方向', () {
    test('我（左侧）说话：源语 → 目标语', () {
      final d = FaceTurn.langs(FaceTurn.left, ('zh', 'en'));
      expect(d.from, 'zh');
      expect(d.to, 'en');
    });

    test('对方（右侧）说话：反过来，目标语 → 源语', () {
      final d = FaceTurn.langs(FaceTurn.right, ('zh', 'en'));
      expect(d.from, 'en');
      expect(d.to, 'zh');
    });

    test('换过语种后按当前语言对算，不是写死的中英', () {
      final d = FaceTurn.langs(FaceTurn.right, ('ja', 'ko'));
      expect(d.from, 'ko');
      expect(d.to, 'ja');
    });

    test('语种栏 swap 之后方向跟着翻', () {
      final before = FaceTurn.langs(FaceTurn.left, ('zh', 'en'));
      final after = FaceTurn.langs(FaceTurn.left, ('en', 'zh'));
      expect(before.to, 'en');
      expect(after.to, 'zh', reason: '交换语种后「我」说的就是英文了');
    });
  });

  group('落行', () {
    test('我说的靠左，对方说的靠右', () {
      expect(FaceTurn.row(FaceTurn.left, 'a', 'b', 'en').right, isFalse);
      expect(FaceTurn.row(FaceTurn.right, 'a', 'b', 'zh').right, isTrue);
    });

    test('src 永远是说话方的原话，mt 是译文', () {
      final r = FaceTurn.row(FaceTurn.right, 'Where is the restroom?', '洗手间在哪里？', 'zh');
      expect(r.src, 'Where is the restroom?');
      expect(r.mt, '洗手间在哪里？');
    });

    test('译文语言跟着行走：左侧行是目标语，右侧行是源语', () {
      // 用户真机反馈：点右侧那条中文译文上的喇叭，报「这句没有可播报的内容」。
      // 根因就是播报语言统一取了目标语，中文文本配英文音素表合成出来是空的。
      final pair = ('zh', 'en');
      final left = FaceTurn.langs(FaceTurn.left, pair);
      final right = FaceTurn.langs(FaceTurn.right, pair);
      expect(FaceTurn.row(FaceTurn.left, 's', 't', left.to).lang, 'en');
      expect(FaceTurn.row(FaceTurn.right, 's', 't', right.to).lang, 'zh');
    });
  });

  group('自动播报范围', () {
    test('两侧都要念：只播一半会让人以为播报坏了', () {
      expect(FaceTurn.shouldAutoSpeak(FaceTurn.right), isTrue);
      expect(FaceTurn.shouldAutoSpeak(FaceTurn.left), isTrue);
    });
  });

  group('历史摘要', () {
    test('面对面是双向对话，用双箭头', () {
      expect(FaceTurn.summaryOf(('zh', 'en'), isEn: false), '中文⇄English');
    });

    test('英文界面下语种名跟着切', () {
      expect(FaceTurn.summaryOf(('zh', 'ja'), isEn: true), 'Chinese⇄Japanese');
    });

    test('不认识的语种码原样显示，不抛', () {
      expect(FaceTurn.summaryOf(('xx', 'en'), isEn: false), 'xx⇄English');
    });
  });

  group('VAD 参数（改版后与听译对齐）', () {
    test('停顿阈值改为 600ms：一轮的边界交给按钮，VAD 只切识别单元', () {
      // 旧版是 1200，理由是「一句 = 一个人说完一轮」，要等对方反应再判句尾。
      // 手动模式下这条前提不成立，1200 只会让每句多等 0.6 秒才出字。
      expect(FaceTurn.hangoverMs, 600);
    });

    test('softCut 打开：连续说话靠句中自然停顿切分，出字才跟手', () {
      // 旧版面对面刻意关掉（怕把一轮拆成两半），现在一轮由按钮划界。
      expect(FaceTurn.softCutMs, 4000);
    });

    test('单段上限给够，但不越过 ASR 的 30s mel 上限', () {
      expect(FaceTurn.maxSegmentMs, 12000);
      expect(FaceTurn.maxSegmentMs, lessThan(30000));
      expect(FaceTurn.maxSegmentMs, greaterThan(FaceTurn.softCutMs));
    });

    test('手动模式才有 5 分钟硬上限：防止忘了点按钮', () {
      expect(FaceTurn.hardLimit, const Duration(minutes: 5));
    });

    test('没出声的兜底要在 5~20s 之间：太短会切掉开口慢的人，太长等于麦一直开着', () {
      expect(FaceTurn.silenceTimeout.inSeconds, inInclusiveRange(5, 20));
    });
  });

  group('joinSegments 拼接整段', () {
    test('中文句子直接相接，不插空格', () {
      expect(
        FaceTurn.joinSegments(['我们下午三点在酒店大堂集合，', '然后一起去海边。']),
        '我们下午三点在酒店大堂集合，然后一起去海边。',
      );
    });

    test('英文被切开时补回空格', () {
      // VAD 软切会把 "how are you" 切成 "how are" + "you"，
      // 直接相接就成了 "how areyou"。
      expect(FaceTurn.joinSegments(['how are', 'you doing']), 'how are you doing');
    });

    test('中文与英文之间不补空格', () {
      expect(FaceTurn.joinSegments(['好的', 'OK']), '好的OK');
    });

    test('空串与纯空白被跳过，首尾空格被裁掉', () {
      expect(FaceTurn.joinSegments(['', '   ', ' 你好 ']), '你好');
      expect(FaceTurn.joinSegments(const []), '');
    });
  });

  group('clock 计时文案', () {
    test('mm:ss 补零', () {
      expect(FaceTurn.clock(Duration.zero), '00:00');
      expect(FaceTurn.clock(const Duration(seconds: 19)), '00:19');
      expect(FaceTurn.clock(const Duration(minutes: 3, seconds: 5)), '03:05');
      expect(FaceTurn.clock(const Duration(minutes: 12)), '12:00');
    });
  });

  group('录音波形', () {
    test('同一根柱子在不同时刻高度不同（会动）', () {
      expect(FaceTurn.barScale(0, 0), isNot(closeTo(FaceTurn.barScale(0.25, 0), 1e-6)));
    });

    test('峰值不超过 1、谷值不低于 0.4 —— 不撑破浮层也不消失', () {
      for (var i = 0; i < 7; i++) {
        for (var step = 0; step <= 100; step++) {
          final s = FaceTurn.barScale(step / 100, i);
          expect(s, lessThanOrEqualTo(1.0 + 1e-9));
          expect(s, greaterThanOrEqualTo(0.4 - 1e-9));
        }
      }
    });

    test('同一时刻相邻柱子不同相（不是整体一起呼吸）', () {
      expect(
        FaceTurn.barScale(0.3, 0),
        isNot(closeTo(FaceTurn.barScale(0.3, 1), 1e-6)),
      );
    });
  });

  group('静音自动收麦判据', () {
    // 回归的是真机上那条 bug：麦克风流悄悄死掉（蓝牙路由切换 / 来电之后
    // `record` 不抛错也不结束，只是不再推数据），VAD 永远 inSpeech=false、
    // 也永远没有字，界面十秒后弹「没听到声音，已收回麦克风」—— 用户明明
    // 对着它说了一整句。
    test('麦克风一块 PCM 都没送来 → 不算「没说话」，交给看门狗去救', () {
      expect(
        FaceTurn.noSpeechAt(hadAudio: false, inSpeech: false, hasText: false),
        isFalse,
      );
    });

    test('有音频、没人说话、也没字 → 才允许自动收回', () {
      expect(
        FaceTurn.noSpeechAt(hadAudio: true, inSpeech: false, hasText: false),
        isTrue,
      );
    });

    test('正在说话时不收起（哪怕还没有字）', () {
      expect(
        FaceTurn.noSpeechAt(hadAudio: true, inSpeech: true, hasText: false),
        isFalse,
      );
    });

    test('已经有字就不收回（用户说过的话不能白说）', () {
      expect(
        FaceTurn.noSpeechAt(hadAudio: true, inSpeech: false, hasText: true),
        isFalse,
      );
    });
  });
}
