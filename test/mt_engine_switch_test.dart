import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/languages.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';

/// 方案 14：MT 引擎恒为 Qwen3-0.6B int4。
///
/// 这里锁的是「引擎枚举 / 引擎实例 / 语种分流」三件事。原来这个文件测的是双引擎
/// 切换与语种对映射 —— 那些分支已经随 ML Kit Translate 一并删除，改钉住单引擎
/// 不变量，防止老代码复活时没有测试报红。
void main() {
  test('MtEngine 只剩 qwen3，旧存档与脏值都映射到它', () async {
    expect(MtEngine.values, [MtEngine.qwen3]);
    expect(MtEngine.qwen3.id, 'qwen3');
    expect(MtEngine.qwen3.label, 'Qwen3-0.6B');

    for (final raw in <String?>[null, 'mlkit', 'qwen3', 'qwen3-1.7b', 'garbage']) {
      final state = AppState();
      addTearDown(state.dispose);
      await state.bindStore(raw == null ? MemoryStore() : MemoryStore({'mt.engine': raw}));
      expect(state.selectedMtEngine, MtEngine.qwen3, reason: '存档值 $raw');
    }
  });

  test('翻译引擎与语音页引擎都指向同一个 Qwen3 实例', () async {
    final state = AppState();
    addTearDown(state.dispose);
    await state.bindStore(MemoryStore());

    expect(state.translatorEngine, same(state.qwen3Engine));
    expect(state.voiceTranslatorEngine, same(state.translatorEngine));
    expect(state.engineOf(MtEngine.qwen3), same(state.qwen3Engine));
  });

  test('语种分流：文字 119 / 语音 28 / 拍照为 OCR ∩ Qwen3', () async {
    final state = AppState();
    addTearDown(state.dispose);
    await state.bindStore(MemoryStore());

    expect(Languages.forEngine(MtEngineId.qwen3).length, 119);
    expect(state.languagesFor('/s-text', isSource: true).length, 119);
    expect(state.languagesFor('/s-listen', isSource: true).length, 28);
    expect(state.languagesFor('/s-face', isSource: true).length, 28);

    final camera = state.languagesFor('/s-camera', isSource: true);
    expect(camera.length, lessThan(119));
    expect(camera.length, greaterThan(60));
    expect(camera.every((l) => Languages.ocrSupported(l.code)), isTrue,
        reason: '拍照语种必须全部能被 OCR 识别');
  });
}
