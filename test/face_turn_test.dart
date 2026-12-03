import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/features/face/face_turn.dart';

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
    test('只念对方那一轮：我自己的话不用念给自己听', () {
      expect(FaceTurn.shouldAutoSpeak(FaceTurn.right), isTrue);
      expect(FaceTurn.shouldAutoSpeak(FaceTurn.left), isFalse);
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

  group('VAD 参数', () {
    test('停顿阈值长于听译页的 600ms：面对面会停下来等对方反应', () {
      expect(FaceTurn.hangoverMs, greaterThan(600));
    });

    test('单轮上限给够，但不越过 ASR 的 30s mel 上限', () {
      expect(FaceTurn.maxSegmentMs, greaterThan(FaceTurn.hangoverMs));
      expect(FaceTurn.maxSegmentMs, lessThanOrEqualTo(30000));
    });

    test('没出声的兜底要在 5~20s 之间：太短会切掉开口慢的人，太长等于麦一直开着', () {
      expect(FaceTurn.silenceTimeout.inSeconds, inInclusiveRange(5, 20));
    });
  });
}
