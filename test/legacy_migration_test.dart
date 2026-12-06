import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/legacy_migration.dart';

/// 语音合成合包迁移（`tts.kokoro-zh` + `tts.supertonic-3` → `tts.all`）的单测。
///
/// 这段代码只在「老版本装过、升上来」的用户机器上跑，新装用户永远走不到 ——
/// 也就是说，日常自测（清数据重装）**测不到它**。历史上它的三个坑都是靠读代码
/// 才发现的，所以这里用临时目录把盘上布局摆出来，纯 Dart 跑：
///
///   1. 两个老包删掉后，用户不该被要求重下 459 MB（文件必须真的搬过去）；
///   2. `.xz` 与 `.onnx` 文件名不同，不登记进解压清单就会被判「缺文件」；
///   3. `_tasks.json` 里老 id 不删，冷启动会 restore 成两个永远 0% 的僵尸任务。
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('legacy_migration_test_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File> put(String rel, [String content = 'x']) async {
    final f = File('${root.path}/$rel');
    await f.parent.create(recursive: true);
    await f.writeAsString(content);
    return f;
  }

  Future<Map<String, dynamic>> readJson(String rel) async =>
      jsonDecode(await File('${root.path}/$rel').readAsString()) as Map<String, dynamic>;

  test('老双包迁进合包：文件搬齐、marker 合并、.xz 登记、僵尸任务清掉', () async {
    // 多语种包：onnx 子目录 + 音色
    await put('tts.supertonic-3/onnx/vocoder.onnx', 'voc');
    await put('tts.supertonic-3/onnx/duration_predictor.onnx', 'dur');
    await put('tts.supertonic-3/voice_styles/F1.json', 'style');
    await put(
      'tts.supertonic-3/_unpacked.json',
      jsonEncode({
        'onnx/vocoder.onnx.xz': {'path': 'onnx/vocoder.onnx', 'size': 3, 'sha256': ''},
      }),
    );

    // 中文包：三件套在包根
    await put('tts.kokoro-zh/model.onnx', 'zh');
    await put('tts.kokoro-zh/zh_g2p.json', '{}');
    await put(
      'tts.kokoro-zh/_unpacked.json',
      jsonEncode({
        'zh_g2p.json.xz': {'path': 'zh_g2p.json', 'size': 2, 'sha256': ''},
      }),
    );

    // 老任务记录：两个老 id + 一个无关的
    await put(
      '_tasks.json',
      jsonEncode([
        {'id': 'tts.kokoro-zh', 'state': 'done'},
        {'id': 'tts.supertonic-3', 'state': 'done'},
        {'id': 'asr.qwen3-asr-0.6b', 'state': 'done'},
      ]),
    );

    await LegacyMigration.run(root);

    // 1. 文件真的搬进 tts.all，一个不少（否则用户要重下 459 MB）
    for (final rel in [
      'tts.all/model.onnx',
      'tts.all/zh_g2p.json',
      'tts.all/onnx/vocoder.onnx',
      'tts.all/onnx/duration_predictor.onnx',
      'tts.all/voice_styles/F1.json',
    ]) {
      expect(await File('${root.path}/$rel').exists(), isTrue, reason: '$rel 没搬过去');
    }
    // 老目录要清掉，否则一直占空间且没人认领
    expect(await Directory('${root.path}/tts.kokoro-zh').exists(), isFalse);
    expect(await Directory('${root.path}/tts.supertonic-3').exists(), isFalse);

    // 2. 两个老包的解压记录都合并进新目录，`.xz` 键与 `path` 都要在
    final marker = await readJson('tts.all/_unpacked.json');
    for (final key in ['onnx/vocoder.onnx.xz', 'zh_g2p.json.xz']) {
      expect(marker.containsKey(key), isTrue, reason: '$key 丢了 → 会被判缺文件');
      expect((marker[key] as Map)['path'], isNot(key), reason: 'path 必须是解压后的真实文件名');
    }
    // 老包未压缩、新包以 .xz 下发的那几份也必须登记，否则同样判缺失
    for (final rel in LegacyMigrationXzOnRemote.forTest) {
      final plain = File('${root.path}/tts.all/$rel');
      if (await plain.exists()) {
        expect(marker.containsKey('$rel.xz'), isTrue, reason: '$rel 未登记为已解压');
        expect((marker['$rel.xz'] as Map)['size'], await plain.length(),
            reason: 'size 要填盘上真实字节数，填 0 会白丢一层校验');
      }
    }

    // 3. 僵尸任务清掉，无关任务保留
    final tasks = jsonDecode(await File('${root.path}/_tasks.json').readAsString()) as List;
    final ids = tasks.map((e) => (e as Map)['id']).toList();
    expect(ids, ['asr.qwen3-asr-0.6b']);

    // 4. 完成标记落盘
    expect(await File('${root.path}/${LegacyMigration.doneMarker}').exists(), isTrue);
  });

  test('幂等：标记在就直接返回，不会把用户删掉的包再"搬"回来', () async {
    await put('tts.all/model.onnx', 'new');
    await put('${LegacyMigration.doneMarker}', '2026-12-06T00:00:00Z');
    await put('tts.kokoro-zh/model.onnx', 'old');

    await LegacyMigration.run(root);

    // 标记优先：老目录原样留着给人手动清，不能反过来覆盖新目录
    expect(await File('${root.path}/tts.all/model.onnx').readAsString(), 'new');
    expect(await Directory('${root.path}/tts.kokoro-zh').exists(), isTrue);
  });

  test('全新安装：什么都不建、也不写标记（下载走正常流程）', () async {
    await LegacyMigration.run(root);

    expect(await Directory('${root.path}/tts.all').exists(), isFalse);
    expect(await File('${root.path}/${LegacyMigration.doneMarker}').exists(), isFalse);
  });

  test('同名文件冲突：保留新目录那份，删掉老包的（不能倒过来覆盖）', () async {
    await put('tts.all/model.onnx', 'NEW');
    await put('tts.kokoro-zh/model.onnx', 'OLD');
    await put('tts.kokoro-zh/voice.npy', 'npy');

    await LegacyMigration.run(root);

    expect(await File('${root.path}/tts.all/model.onnx').readAsString(), 'NEW',
        reason: '老包可能只下了一半，它的文件不能盖掉新解压好的');
    expect(await File('${root.path}/tts.all/voice.npy').exists(), isTrue,
        reason: '没有冲突的文件仍要搬过来');
  });

  group('reclaimAsrEncoder', () {
    test('动态长度版在 → 删掉 191 MB 的无用 fixed 编码器并返回字节数', () async {
      await put('asr.qwen3-asr-0.6b/asr_encoder_dyn_int8.onnx', 'dyn');
      final fixed = await put('asr.qwen3-asr-0.6b/asr_encoder_fixed_int8.onnx', 'x' * 100);

      final freed = await LegacyMigration.reclaimAsrEncoder(root);

      expect(freed, 100);
      expect(await fixed.exists(), isFalse);
      expect(await File('${root.path}/asr.qwen3-asr-0.6b/asr_encoder_dyn_int8.onnx').exists(),
          isTrue);
    });

    test('只有 fixed、没有 dyn → 一个字节都不动（删了就没引擎可用）', () async {
      final fixed = await put('asr.qwen3-asr-0.6b/asr_encoder_fixed_int8.onnx', 'x' * 50);

      expect(await LegacyMigration.reclaimAsrEncoder(root), 0);
      expect(await fixed.exists(), isTrue);
    });

    test('包还没下过 → 返回 0，不抛异常', () async {
      expect(await LegacyMigration.reclaimAsrEncoder(root), 0);
    });
  });
}

/// 只为测试暴露「老包未压缩、新包以 .xz 下发」的那份清单。
///
/// 生产代码里它是 `LegacyMigration` 的私有常量；测试要逐条核对登记情况，
/// 复制一份清单进去又会在代码改动时静默漂移 —— 所以开一个只读入口。
extension LegacyMigrationXzOnRemote on LegacyMigration {
  static const List<String> forTest = [
    'onnx/duration_predictor.onnx',
    'onnx/text_encoder.onnx',
    'onnx/vector_estimator.onnx',
    'onnx/vocoder.onnx',
  ];
}
