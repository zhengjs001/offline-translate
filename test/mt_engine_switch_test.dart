import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';
import 'package:kunjingai_offline_translate/src/engine/translator_engine.dart';

/// MT 引擎切换（见 `docs/翻译引擎切换需求.md`）。
///
/// 这里锁的是**路由与语种表**，不碰 ONNX / ML Kit 通道：真机才需要模型，
/// 单测只验「选谁就按谁算」。
void main() {
  group('选择持久化', () {
    test('冷启动读回上次的选择', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await state.bindStore(MemoryStore({'mt.engine': 'qwen3'}));
      expect(state.selectedMtEngine, MtEngine.qwen3);

      // 缺键 / 脏值一律回 ML Kit（默认值），不能让 App 起不来。
      final fresh = AppState();
      addTearDown(fresh.dispose);
      await fresh.bindStore(MemoryStore());
      expect(fresh.selectedMtEngine, MtEngine.mlkit);

      final dirty = AppState();
      addTearDown(dirty.dispose);
      await dirty.bindStore(MemoryStore({'mt.engine': 'qwen3-1.7b'}));
      expect(dirty.selectedMtEngine, MtEngine.mlkit);
    });

    test('切换后写入 store', () async {
      final store = MemoryStore();
      final state = AppState();
      addTearDown(state.dispose);
      await state.bindStore(store);
      state.setMtEngine(MtEngine.qwen3);
      expect(store.values['mt.engine'], 'qwen3');
    });
  });

  group('语种表按引擎过滤', () {
    test('ML Kit 59 / Qwen3 119 / 并集 122', () {
      expect(Languages.forEngine(MtEngineId.mlkit).length, 59);
      expect(Languages.forEngine(MtEngineId.qwen3).length, 119);
      final union = {...Languages.forEngine(MtEngineId.mlkit).map((l) => l.code)};
      union.addAll(Languages.forEngine(MtEngineId.qwen3).map((l) => l.code));
      expect(union.length, 122);
    });

    test('ML Kit 的语种在 Qwen3 下要有去处（存在或可映射）', () {
      // 三个例外是有意为之：`eo` 真没有，`no`/`sq` 由 nb/als 顶替。除此之外
      // 每一个 ML Kit 语种都必须能切过去，否则用户切完引擎会「选不中当前项」。
      final qwen = Languages.forEngine(MtEngineId.qwen3).map((l) => l.code).toSet();
      final gaps = <String>[];
      for (final l in Languages.forEngine(MtEngineId.mlkit)) {
        final mapped = Languages.mapForEngine(l.code, MtEngineId.qwen3);
        if (!qwen.contains(l.code) && mapped == null) gaps.add(l.code);
      }
      // 唯一的真缺口是世界语：Qwen3 的 119 种里没有它，也没有近似语言可顶。
      // 切过去会指名告知用户并回退默认，不是静默丢语种。
      expect(gaps, ['eo']);
    });

    test('语音两页恒 28 种，且两个引擎都覆盖', () {
      final state = AppState();
      addTearDown(state.dispose);
      final a = state.languagesFor(AppRoutes.listen, isSource: true).map((l) => l.code).toSet();
      final b = state.languagesFor(AppRoutes.face, isSource: false).map((l) => l.code).toSet();
      expect(a.length, 28);
      expect(a, b);
      final qwen = Languages.forEngine(MtEngineId.qwen3).map((l) => l.code).toSet();
      expect(a.difference(qwen), isEmpty, reason: '28 种必须全在 Qwen3 集合内');
    });

    test('文字页语种数随引擎变', () {
      final state = AppState();
      addTearDown(state.dispose);
      expect(state.languagesFor(AppRoutes.text, isSource: true).length, 59);
      state.setMtEngine(MtEngine.qwen3);
      expect(state.languagesFor(AppRoutes.text, isSource: true).length, 119);
    });
  });

  group('切引擎时的语种校正（三级）', () {
    test('Qwen3 不支持的语种回退默认并指名报告', () {
      final state = AppState();
      addTearDown(state.dispose);
      state.setLang(AppRoutes.text, src: 'eo', tgt: 'en');
      final outcome = state.setMtEngine(MtEngine.qwen3);
      expect(outcome.dropped, contains('eo'));
      expect(state.langPair(AppRoutes.text), ('zh', 'en'));
    });

    test('有对等项的语种静默映射（no→nb / sq→als）', () {
      final state = AppState();
      addTearDown(state.dispose);
      state.setLang(AppRoutes.text, src: 'no', tgt: 'sq');
      final outcome = state.setMtEngine(MtEngine.qwen3);
      expect(outcome.dropped, isEmpty);
      expect(state.langPair(AppRoutes.text), ('nb', 'als'));
    });

    test('切回 ML Kit 时三字母码回退（yue 无处可去）', () {
      final state = AppState();
      addTearDown(state.dispose);
      state.setMtEngine(MtEngine.qwen3);
      state.setLang(AppRoutes.text, src: 'yue', tgt: 'en');
      final outcome = state.setMtEngine(MtEngine.mlkit);
      expect(outcome.dropped, contains('yue'));
      expect(state.langPair(AppRoutes.text).$1, 'zh');
    });

    test('两个都支持的语种原样保留', () {
      final state = AppState();
      addTearDown(state.dispose);
      state.setLang(AppRoutes.camera, src: 'ja', tgt: 'ko');
      final outcome = state.setMtEngine(MtEngine.qwen3);
      expect(outcome.changed, isFalse);
      expect(state.langPair(AppRoutes.camera), ('ja', 'ko'));
    });
  });

  group('三道闸', () {
    test('整包没就绪 → 回退 ML Kit，并给出原因', () async {
      final state = AppState();
      addTearDown(state.dispose);
      state.setMtEngine(MtEngine.qwen3);
      final resolved = await state.resolveMtEngine();
      expect(resolved, MtEngine.mlkit);
      expect(state.mtFallbackReason, 'pack');
    });

    test('引擎标识：两个真实引擎各自可辨', () {
      final state = AppState();
      addTearDown(state.dispose);
      expect(engineIdOf(state.engineOf(MtEngine.mlkit)), MtEngineId.mlkit);
      expect(engineIdOf(state.engineOf(MtEngine.qwen3)), MtEngineId.qwen3);
      // Qwen3 的语种能力 = 119 条列表，不是「不限制」。
      expect(supportedLangsOf(state.engineOf(MtEngine.qwen3))?.length, 119);
    });
  });
}
