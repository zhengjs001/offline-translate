import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/infer_gate.dart';

/// 闸门是全局单例：每个用例自己拼「谁先谁后」，跑完必须回到空闲。
void main() {
  final gate = InferGate.instance;

  tearDown(() {
    // 老化窗口是全局可改的，别让它污染下一个用例。
    InferGate.agingMs = 2000;
    expect(gate.busy, isFalse, reason: '用例结束时闸必须已释放');
  });

  test('同一时刻只跑一路：第二段一定等第一段结束', () async {
    final log = <String>[];
    final first = gate.run(InferGate.asr, 'a', () async {
      log.add('a-in');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      log.add('a-out');
    });
    final second = gate.run(InferGate.mt, 'b', () async {
      log.add('b-in');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      log.add('b-out');
    });
    await Future.wait([first, second]);
    expect(log, ['a-in', 'a-out', 'b-in', 'b-out']);
  });

  test('高优先级插队：ASR 排在后到的位置也先跑', () async {
    final log = <String>[];
    // 先让 tts 占住 60 ms。
    final holder = gate.run(InferGate.tts, 'hold', () async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await Future<void>.delayed(const Duration(milliseconds: 5));

    // 两个都在等：tts 先到，asr 后到 —— 交棒时 asr 应该先拿到。
    final low = gate.run(InferGate.tts, 'tts', () async {
      log.add('tts');
    });
    final high = gate.run(InferGate.asr, 'asr', () async {
      log.add('asr');
    });

    await Future.wait([holder, low, high]);
    expect(log, ['asr', 'tts']);
  });

  test('老化：等久了的播报能顶到识别前面，不会饿死', () async {
    InferGate.agingMs = 30;
    final log = <String>[];

    // 一个 120 ms 的长活占住闸，让 tts 等足两个老化窗口。
    final holder = gate.run(InferGate.mt, 'hold', () async {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await Future<void>.delayed(const Duration(milliseconds: 5));

    final low = gate.run(InferGate.tts, 'tts', () async {
      log.add('tts');
    });
    // tts 已经排了 100 ms（≈3 个窗口），有效优先级追平 ASR。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final high = gate.run(InferGate.asr, 'asr', () async {
      log.add('asr');
    });

    await Future.wait([holder, low, high]);
    expect(log, ['tts', 'asr'], reason: 'tts 等到超龄后应先跑，否则连续说话会饿死播报');
  });

  test('body 抛异常也交棒，后面的不会被卡死', () async {
    await expectLater(
      gate.run(InferGate.asr, 'boom', () async => throw StateError('x')),
      throwsStateError,
    );
    // 闸已释放：这一句能正常跑完而不是死等。
    final out = await gate.run(InferGate.mt, 'after', () async => 42);
    expect(out, 42);
  });
}
