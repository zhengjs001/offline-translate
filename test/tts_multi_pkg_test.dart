import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_translate/engine/package_index.dart';

/// TTS 多包回归（方案 B：moss 中文 + supertonic 多语种）。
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
        _spec(id: 'tts.moss-nano-int8', kind: 'tts', isDefault: true),
        _spec(id: 'tts.supertonic-3', kind: 'tts'),
      ]);

      expect(map['tts'], 'tts.moss-nano-int8', reason: 'default 的那条接管旧别名');
      expect(map['tts.supertonic-3'], 'tts.supertonic-3');
      expect(map.length, 2, reason: '两条都要在，不能互相覆盖');
    });

    test('只有一个 tts 包时行为与旧实现一致', () {
      final map = buildUiIdMap([_spec(id: 'tts.moss-nano-int8', kind: 'tts', isDefault: true)]);
      expect(map, {'tts': 'tts.moss-nano-int8'});
    });

    test('asr / mt 映射不受 TTS 改动影响', () {
      final map = buildUiIdMap([
        _spec(id: 'asr.qwen3-asr-0.6b', kind: 'asr'),
        _spec(id: 'mt.qwen3-0.6b', kind: 'mt'),
        _spec(id: 'mt.qwen3-1.7b', kind: 'mt'),
        _spec(id: 'tts.moss-nano-int8', kind: 'tts', isDefault: true),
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
      expect(tts.length, 2, reason: 'Kokoro 已下线，只剩中文与多语种两个包');

      // 中文包必须接管旧别名 `tts`：AppState.requiredPkgIds 里的 'tts' 靠它解析，
      // 没有 default 的话首启必装门控会指向一个不存在的包。
      expect(tts.firstWhere((s) => s.id == 'tts.moss-nano-int8').isDefault, isTrue,
          reason: '中文是必装包，必须接管 tts 别名');
      expect(tts.firstWhere((s) => s.id == 'tts.supertonic-3').isDefault, isFalse,
          reason: '多语种包按语种按需下载，不能抢默认');

      for (final id in ['tts.moss-nano-int8', 'tts.supertonic-3']) {
        final spec = tts.firstWhere((s) => s.id == id);
        expect(spec.sources['cn']!.repo, 'zhengjs008/yileme-tts');
        expect(spec.sources['cn']!.tag, 'tts-v1.0.0', reason: '必须用不可变 tag，不能引 master');
        expect(spec.sources['cn']!.isPlaceholder, isFalse);
      }
    });

    test('totalBytes 与镜像清单一致（逐字节）', () {
      // 数字来自 tool/mirror_models.py 的 verify 结果，改包必须同步改这两处。
      expect(specs.firstWhere((s) => s.id == 'tts.moss-nano-int8').totalBytes, 243426041);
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
      expect(map['tts'], 'tts.moss-nano-int8', reason: '中文包接管旧别名 tts');
    });
  });
}
