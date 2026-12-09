import 'dart:async';

import 'package:flutter/foundation.dart';

import 'diag.dart';

/// 全局推理闸：同一时刻只允许**一路** ONNX 推理在跑。
///
/// **为什么必须串行**：ASR / MT / TTS 三套引擎都在主 isolate 上跑 ORT，
/// 拿的是同一个线程。并发的实测结果不是「快一倍」，而是互相把对方拖慢四五倍：
///
/// ```
/// 10:37:57  tts 开始合成
/// 10:38:09  tts: 起播 12352ms         ← 合成 12.3 s（空闲时 2.8 s）
/// 10:38:12  识别 10344ms 3.4s        ← 同期识别 10.3 s（空闲时 2.6 s）
/// ```
///
/// 两件事串起来是 2.6 + 2.8 = 5.4 s，并起来是 10.3 + 12.3 = 22.6 s。
///
/// **优先级**（数字小的先跑，同级 FIFO）：
/// - [asr] 最高：字幕是用户直接盯的东西，慢一拍就被察觉；
/// - [mt] 次之：译文决定「能不能听懂」；
/// - [tts] 最低：声音晚一点可以忍，而且 [ListenSpeak] 本来就会丢掉跟不上的句子。
///
/// **不抢占**：正在跑的那一段一定跑完才交棒。所以最坏等待 = 一段推理的时长
/// （ASR 一段 ≤3 s、MT 一次 ≤3 s、TTS 一个 piece ≤3 s）。调用方要把长活切成
/// 「≤3 s 一块」再进闸 —— [SupertonicTtsEngine.synthesize] 就是按 piece 进闸的。
///
/// **防饿死**：连续说话时 ASR 一句接一句，纯优先级会让播报永远排不上。所以
/// 加了老化 —— 每等满 [_agingMs] 升一级，等 4 s 的 TTS 就能顶到 ASR 前面。
class InferGate {
  InferGate._();

  static final InferGate instance = InferGate._();

  /// 字幕：最高优先级。
  static const int asr = 0;

  /// 翻译。
  static const int mt = 1;

  /// 播报合成：最低优先级，随时可以等。
  static const int tts = 2;

  /// 等满这么久升一级有效优先级（见类注释的「防饿死」）。
  ///
  /// 可改只为单测能把老化压到几十毫秒，生产代码不要动。
  @visibleForTesting
  static int agingMs = 2000;

  bool _busy = false;
  String _owner = '';

  final List<_Ticket> _queue = <_Ticket>[];

  /// 有没有推理在跑（含等待者）。
  bool get busy => _busy;

  /// 当前占用者的 tag，仅供日志。
  String get owner => _owner;

  /// 老化后的有效优先级：越小越先跑。
  static int _effective(_Ticket t, DateTime now) {
    final ms = agingMs < 1 ? 1 : agingMs;
    final steps = now.difference(t.since).inMilliseconds ~/ ms;
    final p = t.priority - steps;
    return p < asr ? asr : p;
  }

  /// 在闸内跑 [body]。
  ///
  /// **禁止嵌套**：同一段逻辑里再调一次 `run` 会死等（闸不重入）。三个引擎
  /// 之间没有互相调用，正常不会踩到；跨引擎组合必须在最外层分别进闸。
  Future<T> run<T>(int priority, String tag, Future<T> Function() body) async {
    final ticket = _Ticket(priority, tag);
    // 插到「第一个有效优先级比我低」的位置；同优先级自然 FIFO（排在它们后面）。
    // 每次插入都重算排队者的有效优先级，老化的才算得准。
    final now = DateTime.now();
    final mine = _effective(ticket, now);
    var at = _queue.length;
    while (at > 0 && _effective(_queue[at - 1], now) > mine) {
      at--;
    }
    _queue.insert(at, ticket);

    final sw = Stopwatch()..start();
    if (_busy || !identical(_queue.first, ticket)) {
      // 唤醒方（上一个持有者的 finally）会把我从队首摘掉再 complete。
      await ticket.gate.future;
      final waited = sw.elapsedMilliseconds;
      // 只记「真的等久了」的：200 ms 以下属于正常交接，记了反而淹掉日志。
      if (waited >= 200) {
        unawaited(diagLog('gate: $tag 等 ${waited}ms'
            '${_owner.isEmpty ? '' : '（$_owner 在跑）'}'));
      }
    } else {
      _queue.removeAt(0);
    }

    _busy = true;
    _owner = tag;
    try {
      return await body();
    } finally {
      _busy = false;
      _owner = '';
      if (_queue.isNotEmpty) {
        _queue.removeAt(0).gate.complete();
      }
    }
  }
}

class _Ticket {
  _Ticket(this.priority, this.tag) : since = DateTime.now();

  final int priority;
  final String tag;

  /// 开始排队的时间，用于老化。
  final DateTime since;
  final Completer<void> gate = Completer<void>();
}
