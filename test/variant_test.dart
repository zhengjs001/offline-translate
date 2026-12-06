import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/package_index.dart';

/// W8 档位变体选择回归。
///
/// index 里同一个包 id 会出现多条（int8 / int8g），它们是同一逻辑包的档位变体。
/// 之前 main.dart 直接遍历 upsert，后写的低配变体会覆盖高配 ——
/// 6 GB 以上机型实际也拿到 int8g。这里把选择规则钉住。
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
    sources: const {'cn': RepoSource(repo: 'r', tag: 't')},
    ramMbMax: ramMbMax,
  );
}

void main() {
  final int8 = _spec(id: 'mt.qwen3-0.6b', minRam: 6000, isDefault: true, variant: 'int8');
  final int8g = _spec(id: 'mt.qwen3-0.6b', minRam: 4000, ramMbMax: 6000, variant: 'int8g', priority: 2);

  test('大内存机型拿高配变体（int8）', () {
    final out = resolveVariants([int8, int8g], ramMb: 8000);
    expect(out.length, 1);
    expect(out.single.variant, 'int8');
  });

  test('中低内存机型拿低配变体（int8g）', () {
    final out = resolveVariants([int8, int8g], ramMb: 4500);
    expect(out.single.variant, 'int8g');
  });

  test('内存未知取 default 标记的那条', () {
    final out = resolveVariants([int8g, int8], ramMb: null);
    expect(out.single.variant, 'int8');
  });

  test('全都跑不动时返回门槛最低的一条（交给 UI 拦，不在这里隐藏）', () {
    final out = resolveVariants([int8, int8g], ramMb: 2000);
    expect(out.single.variant, 'int8g');
  });

  test('单条定义原样透传', () {
    final asr = _spec(id: 'asr.qwen3-asr-0.6b', minRam: 4500);
    final out = resolveVariants([asr], ramMb: 3000);
    expect(out.single.id, 'asr.qwen3-asr-0.6b');
  });

  test('不同 id 之间互不影响，并保持 index 原有顺序', () {
    final asr = _spec(id: 'asr.x', minRam: 4500);
    final tts = _spec(id: 'tts.y', minRam: 4500);
    final out = resolveVariants([asr, int8, tts, int8g], ramMb: 8000);
    expect(out.map((e) => e.id), ['asr.x', 'mt.qwen3-0.6b', 'tts.y']);
    expect(out[1].variant, 'int8');
  });
}
