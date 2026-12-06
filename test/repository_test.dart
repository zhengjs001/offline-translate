import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/app_state.dart';

/// W5 历史仓库单测（04 §7.1「历史仓库」）：去重、顺序、多类型隔离。
void main() {
  HistoryEntry entry(String key, String type) => HistoryEntry(
        type: type,
        summary: '$type · 中文→English',
        meta: '1 句 · 2026-11-30 12:00',
        src: '你好',
        mt: 'Hello',
        key: key,
      );

  test('同 key 只写一条（TC-CM-05 拍照去重契约）', () {
    final state = AppState();
    addTearDown(state.dispose);

    state.addHistory(entry('camera-shot-1', '拍照翻译'));
    state.addHistory(entry('camera-shot-1', '拍照翻译'));
    expect(state.history.length, 1);
  });

  test('新 key 追加到头部（最新在前）', () {
    final state = AppState();
    addTearDown(state.dispose);

    state.addHistory(entry('text-1', '文字翻译'));
    state.addHistory(entry('listen-2', '同声听译'));
    expect(state.history.length, 2);
    expect(state.history.first.key, 'listen-2');
    expect(state.history.last.key, 'text-1');
  });

  test('多类型共存，字段完整', () {
    final state = AppState();
    addTearDown(state.dispose);

    for (final type in ['文字翻译', '同声听译', '面对面', '拍照翻译']) {
      state.addHistory(entry('key-$type', type));
    }
    expect(state.history.length, 4);
    expect(state.history.map((e) => e.type).toSet(), {'文字翻译', '同声听译', '面对面', '拍照翻译'});
    for (final e in state.history) {
      expect(e.src, '你好');
      expect(e.mt, 'Hello');
      expect(e.summary, contains('中文→English'));
    }
  });

  test('语种对按路由隔离，互不影响', () {
    final state = AppState();
    addTearDown(state.dispose);

    expect(state.langPair('/s-text'), ('zh', 'en'));
    state.setLang('/s-text', src: 'ja');
    state.setLang('/s-face', src: 'ko', tgt: 'ja');

    expect(state.langPair('/s-text'), ('ja', 'en'));
    expect(state.langPair('/s-face'), ('ko', 'ja'));
    expect(state.langPair('/s-camera'), ('zh', 'en'));
  });
}
