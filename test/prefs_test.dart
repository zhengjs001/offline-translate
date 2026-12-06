import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';

/// 构造一条历史：key 唯一，其余字段不关心。
HistoryEntry _entry(int i) => HistoryEntry(
      type: 'text',
      summary: '原文 $i',
      meta: '0/3 句 · 简体中文 → English',
      src: '原文 $i',
      mt: '译文 $i',
      key: 'text:$i',
    );

void main() {
  group('跨启动持久化', () {
    test('无存档时保持默认值（主题浅色 / 语言跟随系统 / 空历史）', () async {
      final state = AppState();
      await state.bindStore(MemoryStore());

      expect(state.themeMode, ThemeMode.light);
      expect(state.appLang, AppLang.follow);
      expect(state.history, isEmpty);
      expect(state.langPair('/text'), ('zh', 'en'));

      state.dispose();
    });

    test('主题 / 界面语言 / 语种对 / 历史都能跨实例恢复', () async {
      final store = MemoryStore();

      final first = AppState();
      await first.bindStore(store);
      first.setTheme(ThemeMode.dark);
      first.setAppLang(AppLang.en);
      first.setLang('/text', src: 'ja', tgt: 'zh');
      first.addHistory(_entry(1));
      // 等写入落地（write 是异步的）
      await Future<void>.delayed(Duration.zero);
      first.dispose();

      // 模拟冷启动：同一份存储，新实例
      final second = AppState();
      await second.bindStore(store);

      expect(second.themeMode, ThemeMode.dark, reason: '深色主题应保留');
      expect(second.appLang, AppLang.en, reason: '界面语言应保留');
      expect(second.langPair('/text'), ('ja', 'zh'), reason: '语种对应保留');
      expect(second.history.length, 1);
      expect(second.history.first.summary, '原文 1');
      expect(second.history.first.mt, '译文 1');

      second.dispose();
    });

    test('历史按 key 去重，且只写一条', () async {
      final store = MemoryStore();
      final state = AppState();
      await state.bindStore(store);

      state.addHistory(_entry(1));
      state.addHistory(_entry(1)); // 同 key 重复
      state.addHistory(_entry(2));
      await Future<void>.delayed(Duration.zero);

      expect(state.history.length, 2);
      expect(state.history.first.key, 'text:2', reason: '新记录排在最前');

      final next = AppState();
      await next.bindStore(store);
      expect(next.history.length, 2, reason: '存档里也不应有重复');

      state.dispose();
      next.dispose();
    });

    test('历史超过上限时丢最旧的，存档不无界增长', () async {
      final store = MemoryStore();
      final state = AppState();
      await state.bindStore(store);

      final total = AppState.maxHistoryEntries + 5;
      for (var i = 0; i < total; i++) {
        state.addHistory(_entry(i));
      }
      await Future<void>.delayed(Duration.zero);

      expect(state.history.length, AppState.maxHistoryEntries);
      expect(state.history.first.key, 'text:${total - 1}', reason: '最新在最前');
      expect(
        state.history.any((h) => h.key == 'text:0'),
        isFalse,
        reason: '最旧的应被丢弃',
      );

      final next = AppState();
      await next.bindStore(store);
      expect(next.history.length, AppState.maxHistoryEntries);

      state.dispose();
      next.dispose();
    });

    test('存档损坏时退回默认值，不抛异常', () async {
      final store = MemoryStore({
        'ui.themeMode': 'dark',
        'ui.langPairs': '{这不是 JSON',
        'app.history': 'null',
      });
      final state = AppState();
      await state.bindStore(store); // 不应抛

      // 坏字段各自降级；好字段仍应生效
      expect(state.themeMode, ThemeMode.dark);
      expect(state.langPair('/text'), ('zh', 'en'));
      expect(state.history, isEmpty);

      state.dispose();
    });

    test('历史里缺 key 的坏行被丢弃，其余照常恢复', () async {
      final store = MemoryStore({
        'app.history':
            '[{"k":"text:ok","t":"text","su":"好","m":"m","s":"s","mt":"mt"},'
                '{"t":"text","su":"没有 key"}]',
      });
      final state = AppState();
      await state.bindStore(store);

      expect(state.history.length, 1);
      expect(state.history.first.key, 'text:ok');

      state.dispose();
    });
  });
}
