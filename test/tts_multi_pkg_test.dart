import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/package_index.dart';

/// TTS 多包回归（方案 B：kokoro 中文 + supertonic 多语种）。
///
/// 旧实现里 `main.dart` 写的是 `if (spec.kind == 'tts') idMap['tts'] = spec.id;`，
/// 这是覆盖写：索引里一旦出现两个 tts 包，先遍历到的那条会被静默吃掉，
/// 资源页永远只剩最后一行，且没有任何报错。这组测试把这个行为钉死。

PackageSpec _spec({
  required String id,
  required String kind,
  bool isDefault = false,
  int totalBytes = 1000,
}) {
  return PackageSpec(
    id: id,
    kind: kind,
    variant: 'int8',
    version: '1.0.0',
    versionCode: 100,
    totalBytes: totalBytes,
    minDeviceRamMb: 4500,
    isDefault: isDefault,
    priority: 1,
    manifestPath: 'packages/$kind/$id/1.0.0/manifest.json',
    sources: const {'cn': RepoSource(repo: 'r', ref: 't')},
  );
}

void main() {
  group('buildUiIdMap', () {
    test('多个 tts 包全部保留，默认包接管旧别名 tts', () {
      final map = buildUiIdMap([
        _spec(id: 'tts.kokoro-zh', kind: 'tts', isDefault: true),
        _spec(id: 'tts.supertonic-3', kind: 'tts'),
      ]);

      expect(map['tts'], 'tts.kokoro-zh', reason: 'default 的那条接管旧别名');
      expect(map['tts.supertonic-3'], 'tts.supertonic-3');
      expect(map.length, 2, reason: '两条都要在，不能互相覆盖');
    });

    test('只有一个 tts 包时行为与旧实现一致', () {
      final map = buildUiIdMap([_spec(id: 'tts.kokoro-zh', kind: 'tts', isDefault: true)]);
      expect(map, {'tts': 'tts.kokoro-zh'});
    });

    test('asr / mt 映射不受 TTS 改动影响', () {
      final map = buildUiIdMap([
        _spec(id: 'asr.qwen3-asr-0.6b', kind: 'asr'),
        _spec(id: 'mt.qwen3-0.6b', kind: 'mt'),
        _spec(id: 'tts.kokoro-zh', kind: 'tts', isDefault: true),
      ]);

      expect(map['asr'], 'asr.qwen3-asr-0.6b');
      expect(map['mt1'], 'mt.qwen3-0.6b');
      // 1.7B 已删除：index 里本来就没有它的包，不再有 mt2 别名。
      expect(map.containsKey('mt2'), isFalse);
      expect(map.length, 3);
    });
  });

  group('内置 index', () {
    late List<PackageSpec> specs;

    setUpAll(() {
      final raw = File('packages/kunjingai_offline_translate/assets/index/stable.json').readAsStringSync();
      final root = jsonDecode(raw) as Map<String, dynamic>;
      specs = (root['packages'] as List)
          .cast<Map<String, dynamic>>()
          .map(PackageSpec.fromJson)
          .toList();
    });

    test('语音合成只剩一个合包，指向自有魔搭仓库的固定提交', () {
      final tts = specs.where((s) => s.kind == 'tts').toList();
      expect(tts.length, 1, reason: '中文与 31 语种已合包成 tts.all，不该再摆两张卡');

      // 必须接管旧别名 `tts`：AppState.requiredPkgIds 里的 'tts' 靠它解析，
      // 没有 default 的话首启必装门控会指向一个不存在的包。
      final spec = tts.single;
      expect(spec.id, 'tts.all');
      expect(spec.isDefault, isTrue, reason: '语音合成是必装包，必须接管 tts 别名');
      expect(spec.sources['cn']!.repo, 'zhengjs008/yileme-tts');
      expect(spec.sources['cn']!.isPlaceholder, isFalse);
    });

    test('每个源都必须是 40 位 commit sha，不许出现分支名或 tag', () {
      // 这条是防回归：曾经 4 个包里 3 个写 `tag: "master"`，同一份内置 index
      // 在不同时间会下到不同字节 —— 线上「同版本装出不同模型」且无从复现。
      // 钉 commit sha 才叫内容不可变；写 master / tts-v2.0.0 一律拦下。
      for (final spec in specs) {
        expect(spec.sources, isNotEmpty, reason: '${spec.id} 没有任何下载源');
        for (final e in spec.sources.entries) {
          final src = e.value;
          expect(src.isPlaceholder, isFalse,
              reason: '${spec.id}/${e.key} 还是占位符 ${src.repo}，海外机型会判「源未配置」');
          expect(src.isCommit, isTrue,
              reason: '${spec.id}/${e.key} 的 ref="${src.ref}" 不是 commit sha：'
                  '分支会前移、tag 可被移动，必须写 40 位提交号');
        }
      }
    });

    test('totalBytes 与镜像清单一致（逐字节）', () {
      // 数字来自 tool/dev_source/real/tts/mkbundle.py 输出的一行 total。
      // 4 张 onnx 压 xz 后只降到 92~93%（fp32 权重熵高），整套 450 MB；
      // 改包必须同步改 index 与这里两处。
      expect(specs.firstWhere((s) => s.id == 'tts.all').totalBytes, 450848695);
    });

    test('MT 整包只保留 int4 单档（无 int8 / int8g）', () {
      final mt = specs.where((s) => s.kind == 'mt').toList();
      expect(mt.length, 1, reason: 'Qwen3 整包只应有一条定义');
      final spec = mt.single;
      expect(spec.id, 'mt.qwen3-0.6b');
      expect(spec.variant, 'int4');
      expect(spec.isDefault, isTrue);
      expect(spec.ramMbMax, isNull, reason: '单档不需要机型上界');
      expect(spec.minDeviceRamMb, 3000);
      expect(spec.totalBytes, 541837272);
      expect(spec.manifestPath, contains('qwen3-0.6b-int4'));
      for (final ram in [3000, 3683, 4096, 6000, 8000]) {
        expect(
          resolveVariants(specs, ramMb: ram).where((s) => s.kind == 'mt').single.variant,
          'int4',
          reason: 'ram=$ram 仍必须拿 int4',
        );
      }
    });

    test('解析成 idMap 后 UI 包只剩 asr / tts / mt1', () {
      final map = buildUiIdMap(resolveVariants(specs, ramMb: 6000));
      expect(map.keys.toSet(), {'asr', 'tts', 'mt1'});
      expect(map['tts'], 'tts.all', reason: '合包后 tts 别名指向 tts.all');
    });
  });
}
