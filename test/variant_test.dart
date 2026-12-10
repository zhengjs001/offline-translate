import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/package_index.dart';

/// Qwen3 整包档位回归。
///
/// 2026-12-10 起 index 只保留 int4 单档：不再按机型内存挑 int8 / int8g。
/// `resolveVariants()` 本身仍是通用函数（未来其它包可能有档位），
/// 所以用合成数据保留多档位选择能力的针；真实 index 的单档由
/// `tts_multi_pkg_test.dart` 钉住。
PackageSpec _spec({
  required String id,
  required int minRam,
  bool isDefault = false,
  int? ramMbMax,
  String variant = '',
  int priority = 1,
}) {
  return PackageSpec(
    id: id,
    kind: 'mt',
    variant: variant,
    version: '1.0.0',
    versionCode: 100,
    totalBytes: 1000,
    minDeviceRamMb: minRam,
    isDefault: isDefault,
    priority: priority,
    manifestPath: 'packages/$id-$variant/1.0.0/manifest.json',
    sources: const {'cn': RepoSource(repo: 'r', ref: 't')},
    ramMbMax: ramMbMax,
  );
}

void main() {
  final int4 = _spec(
    id: 'mt.qwen3-0.6b',
    minRam: 3000,
    isDefault: true,
    variant: 'int4',
  );

  test('单档 int4 在所有机型内存下都原样返回', () {
    for (final ram in [null, 2000, 3000, 3683, 4096, 6000, 8000]) {
      final out = resolveVariants([int4], ramMb: ram);
      expect(out.length, 1, reason: 'ram=$ram');
      expect(out.single.variant, 'int4', reason: 'ram=$ram');
      expect(out.single.minDeviceRamMb, 3000);
    }
  });

  test('resolveVariants 仍支持多档位（合成数据，防未来回归）', () {
    final low = _spec(
      id: 'pkg.x',
      minRam: 3000,
      ramMbMax: 4999,
      variant: 'low',
      priority: 2,
    );
    final high = _spec(
      id: 'pkg.x',
      minRam: 5000,
      isDefault: true,
      variant: 'high',
      priority: 1,
    );

    expect(resolveVariants([high, low], ramMb: 6000).single.variant, 'high');
    expect(resolveVariants([high, low], ramMb: 4000).single.variant, 'low');
    expect(resolveVariants([high, low], ramMb: null).single.variant, 'high');
    // 全都跑不动 → 门槛最低的交给 UI 拦，不在这里隐藏。
    expect(resolveVariants([high, low], ramMb: 2000).single.variant, 'low');
  });

  test('单条定义原样透传', () {
    final asr = _spec(id: 'asr.qwen3-asr-0.6b', minRam: 4500);
    final out = resolveVariants([asr], ramMb: 3000);
    expect(out.single.id, 'asr.qwen3-asr-0.6b');
  });

  test('不同 id 之间互不影响，并保持 index 原有顺序', () {
    final asr = _spec(id: 'asr.x', minRam: 4500);
    final tts = _spec(id: 'tts.y', minRam: 4500);
    final out = resolveVariants([asr, int4, tts], ramMb: 8000);
    expect(out.map((e) => e.id), ['asr.x', 'mt.qwen3-0.6b', 'tts.y']);
    expect(out[1].variant, 'int4');
  });
}
