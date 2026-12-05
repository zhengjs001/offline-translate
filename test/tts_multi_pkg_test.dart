import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/package_index.dart';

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
    sources: const {'cn': RepoSource(repo: 'r', tag: 't')},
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
        _spec(id: 'mt.qwen3-1.7b', kind: 'mt'),
        _spec(id: 'tts.kokoro-zh', kind: 'tts', isDefault: true),
      ]);

      expect(map['asr'], 'asr.qwen3-asr-0.6b');
      expect(map['mt1'], 'mt.qwen3-0.6b');
      expect(map['mt2'], 'mt.qwen3-1.7b');
      expect(map.length, 4);
    });
  });

  group('内置 index', () {
    late List<PackageSpec> specs;

    setUpAll(() {
      final raw = File('assets/index/stable.json').readAsStringSync();
      final root = jsonDecode(raw) as Map<String, dynamic>;
      specs = (root['packages'] as List)
          .cast<Map<String, dynamic>>()
          .map(PackageSpec.fromJson)
          .toList();
    });

    test('两个 tts 包都在，且指向自有魔搭固定 tag', () {
      final tts = specs.where((s) => s.kind == 'tts').toList();
      expect(tts.length, 2, reason: 'MeloTTS 已下线，只剩 Kokoro 中文与多语种两个包');

      // 中文包必须接管旧别名 `tts`：AppState.requiredPkgIds 里的 'tts' 靠它解析，
      // 没有 default 的话首启必装门控会指向一个不存在的包。
      expect(tts.firstWhere((s) => s.id == 'tts.kokoro-zh').isDefault, isTrue,
          reason: '中文是必装包，必须接管 tts 别名');
      expect(tts.firstWhere((s) => s.id == 'tts.supertonic-3').isDefault, isFalse,
          reason: '多语种包按语种按需下载，不能抢默认');

      // 两个包各自钉在自己的 tag 上：kokoro 是 tts-v1.3.0（1.0.1，只换音色向量
      // zf_xiaoyi，模型与音素表字节未变），supertonic 仍是 tts-v1.0.0
      // （文件没动，不跟着换，避免无谓地重下一遍）。
      const tags = {
        'tts.kokoro-zh': 'tts-v1.3.0',
        'tts.supertonic-3': 'tts-v1.0.0',
      };
      for (final e in tags.entries) {
        final spec = tts.firstWhere((s) => s.id == e.key);
        expect(spec.sources['cn']!.repo, 'zhengjs008/yileme-tts');
        expect(spec.sources['cn']!.tag, e.value, reason: '必须用不可变 tag，不能引 master');
        expect(spec.sources['cn']!.isPlaceholder, isFalse);
      }
    });

    test('totalBytes 与镜像清单一致（逐字节）', () {
      // 数字来自 tool/mirror_models.py 的 verify 结果，改包必须同步改这两处。
      // 79272904 = model.onnx.xz 78226972 + zh_g2p.json.xz 523564 + voice.npy 522368
      expect(specs.firstWhere((s) => s.id == 'tts.kokoro-zh').totalBytes, 79272904);
      expect(specs.firstWhere((s) => s.id == 'tts.supertonic-3').totalBytes, 401276744);
    });

    test('解析成 idMap 后 4 个 UI 包都在', () {
      final map = buildUiIdMap(resolveVariants(specs, ramMb: 6000));
      expect(map.keys.toSet(), {
        'asr',
        'tts',
        'tts.supertonic-3',
        'mt1',
      });
      expect(map['tts'], 'tts.kokoro-zh', reason: '中文包接管旧别名 tts');
    });
  });
}
