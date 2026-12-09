import 'dart:convert';

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

import 'model_downloader.dart';

/// 资源包定义（由 App 内置 `assets/index/stable.json` 解析得出）。
class PackageSpec {
  final String id;
  final String kind;
  final String variant;
  final String version;
  final int versionCode;
  final int totalBytes;
  final int minDeviceRamMb;
  final bool isDefault;
  final int priority;
  /// 相对 manifest 路径（03 §13.5 步骤 3）。
  final String manifestPath;
  final Map<String, RepoSource> sources;

  /// `preferWhen.ramMbMax`：仅当机型内存**不超过**该值时才适用（前端低配变体）。
  ///
  /// index 里同一个包 id 会有多条 —— 那是同一逻辑包的**档位变体**（如
  /// `mt.qwen3-0.6b` 的 int4 / int8g / int8），不是重复数据，必须按机型选一条。
  final int? ramMbMax;

  const PackageSpec({
    required this.id,
    required this.kind,
    required this.variant,
    required this.version,
    required this.versionCode,
    required this.totalBytes,
    required this.minDeviceRamMb,
    required this.isDefault,
    required this.priority,
    required this.manifestPath,
    required this.sources,
    this.ramMbMax,
  });

  static PackageSpec fromJson(Map<String, dynamic> j) {
    final src = <String, RepoSource>{};
    final rawSources = (j['sources'] as Map?)?.cast<String, dynamic>() ?? {};
    rawSources.forEach((k, v) {
      final m = (v as Map).cast<String, dynamic>();
      src[k] = RepoSource(
        repo: (m['repo'] as String?) ?? '',
        // 兼容旧 index：字段曾叫 tag。
        ref: (m['ref'] as String?) ?? (m['tag'] as String?) ?? '',
      );
    });
    final prefer = (j['preferWhen'] as Map?)?.cast<String, dynamic>();
    return PackageSpec(
      id: j['id'] as String,
      kind: (j['kind'] as String?) ?? '',
      variant: (j['variant'] as String?) ?? '',
      version: (j['version'] as String?) ?? '',
      versionCode: (j['versionCode'] as num?)?.toInt() ?? 0,
      totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
      minDeviceRamMb: (j['minDeviceRamMb'] as num?)?.toInt() ?? 0,
      isDefault: (j['default'] as bool?) ?? false,
      priority: (j['priority'] as num?)?.toInt() ?? 0,
      manifestPath: (j['manifest'] as String?) ?? '',
      sources: src,
      ramMbMax: (prefer?['ramMbMax'] as num?)?.toInt(),
    );
  }
}

class RepoSource {
  final String repo;

  /// 下载用的引用：**应当是 40 位 commit sha**。
  ///
  /// 历史上这里写的是 `tag: "master"`，那是可变引用 —— 同一份内置 index 在不同
  /// 时间会下到不同字节，线上出现「同版本 App 装出不同模型」却无从复现。
  /// git 的 commit sha 本身就是内容地址，钉住它才叫「内容不可变」。
  ///
  /// 兼容旧 index：`ref` 缺失时读 `tag` 字段（见 [PackageSpec.fromJson]）。
  /// 分支名 / tag 名仍能解析，但 [isCommit] 为 false，契约测试会拦下来。
  final String ref;
  const RepoSource({required this.repo, required this.ref});

  /// 仓库名是否仍是占位符（海外仓库尚未建立）。
  bool get isPlaceholder => repo.isEmpty || repo.startsWith('PENDING_');

  /// 是否是可复现的提交号（40 位十六进制）。
  bool get isCommit => RegExp(r'^[0-9a-f]{40}$').hasMatch(ref);
}

/// 下载源解析（03 §7.5.3 / §13.5）。
///
/// 一期只有魔搭（ModelScope）一个源：海外仓库还没建，index 里 `sources.overseas`
/// 已经删掉 —— 留着 `PENDING_HF_REPO` 占位符的后果是海外机型把每个包都判成
/// 「源未配置」，而 cn 源在海外其实下得动。现在 [region] 只用于将来接第二源，
/// 解析规则见 [pick]：两个区域都回落到已配置的那个源。
///
/// 真要接 HF 时改这一处即可：给 [RepositoryResolver] 加一个按 region 选 host 的
/// 分支，并在 index 里补回 `overseas`（写 commit sha，不要写 tag）。
class RepositoryResolver {
  /// 区域：cn / overseas。当前两个值解析结果相同，见类注释。
  final String region;

  /// 调试用基地址覆盖（`--dart-define=PKG_BASE_URL=http://ip:port`）。
  /// 设置后忽略仓库配置，直接把相对路径拼到该地址，便于真机联调。
  final String baseUrlOverride;

  const RepositoryResolver({this.region = 'cn', this.baseUrlOverride = ''});

  static const _modelscopeHost = 'https://modelscope.cn/models';

  static String get _override =>
      const String.fromEnvironment('PKG_BASE_URL', defaultValue: '');

  String get effectiveOverride => baseUrlOverride.isNotEmpty ? baseUrlOverride : _override;

  /// 解析某包的 manifest 地址；源未配置返回 null。
  Uri? manifestUri(PackageSpec spec) {
    final ov = effectiveOverride;
    if (ov.isNotEmpty) {
      return Uri.parse('${_trimSlash(ov)}/${spec.manifestPath}');
    }
    final s = pick(spec);
    if (s == null) return null;
    return Uri.parse('$_modelscopeHost/${s.repo}/resolve/${s.ref}/${spec.manifestPath}');
  }

  /// 按 region → cn → 其它 的顺序，取第一个非占位符的源。
  RepoSource? pick(PackageSpec spec) {
    for (final key in <String>[region, 'cn', 'overseas']) {
      final s = spec.sources[key];
      if (s != null && !s.isPlaceholder) return s;
    }
    for (final s in spec.sources.values) {
      if (!s.isPlaceholder) return s;
    }
    return null;
  }

  static String _trimSlash(String s) => s.endsWith('/') ? s.substring(0, s.length - 1) : s;
}

/// 解析结果：清单 + 是否存在可下载源。
class IndexSnapshot {
  final List<PackageSpec> packages;
  final bool hasConfiguredSource;
  const IndexSnapshot(this.packages, this.hasConfiguredSource);
}

/// 读 App 内置 index（`assets/index/stable.json`）。
class PackageIndexRepository {
  final AssetBundle? bundle;
  const PackageIndexRepository({this.bundle});

  Future<IndexSnapshot> load({RepositoryResolver resolver = const RepositoryResolver()}) async {
    final raw = await (bundle ?? rootBundle).loadString('packages/kunjingai_offline_translate/assets/index/stable.json');
    final root = jsonDecode(raw) as Map<String, dynamic>;
    final list = (root['packages'] as List)
        .cast<Map<String, dynamic>>()
        .map(PackageSpec.fromJson)
        .toList();
    final hasSource = list.any((p) => resolver.manifestUri(p) != null);
    return IndexSnapshot(list, hasSource);
  }
}

/// 由包定义 + 解析器构造下载任务（W8 接入点）。
DlTask? buildTask(PackageSpec spec, RepositoryResolver resolver, {String? sha256}) {
  final uri = resolver.manifestUri(spec);
  if (uri == null) return null;
  return DlTask(
    id: spec.id,
    url: uri,
    sha256: sha256,
    totalBytes: spec.totalBytes,
  );
}

/// UI id → index 包 id。
///
/// 同一个 kind 可能有多条定义（同一逻辑包的档位变体，或历史上 TTS 曾拆成
/// 中文 / 多语种两个包），所以不能一律写 `map[kind] = spec.id` —— 那是覆盖写，
/// 先遍历到的会被后一条静默吃掉，资源页永远只剩最后一行。规则：
/// - `asr` 只有一个包，沿用旧别名 `asr`；
/// - `tts` 里 `default: true` 的那条接管旧别名 `tts`（保持既有页面对 `tts` 的引用
///   与 [requiredPkgIds] 不变）。现在中文与多语种已经合包成 `tts.all`，只剩这一条；
/// - `mt` 只有一个整包（`mt.qwen3-0.6b`，按机型分 int4 / int8g / int8 三个档位），
///   统一映射成旧别名 `mt1`。1.7B 已删除：index 里从来没有它的下载源。
Map<String, String> buildUiIdMap(List<PackageSpec> specs) {
  final out = <String, String>{};
  for (final spec in specs) {
    switch (spec.kind) {
      case 'asr':
        out['asr'] = spec.id;
      case 'tts':
        out[spec.isDefault ? 'tts' : spec.id] = spec.id;
      case 'mt':
        out['mt1'] = spec.id;
    }
  }
  return out;
}

/// 同一包 id 的多条定义里，按机型内存挑一条（档位变体选择）。
///
/// 走 `upsert` 之前必须先过这一步：否则后写的低配变体会覆盖先写的高配变体，
/// 6 GB 以上机型也会拿到 int8g（实测 index 里 `mt.qwen3-0.6b` 就是这个形态）。
///
/// 规则：
/// 1. 内存未知（探测失败）→ 取 `default: true` 的那条，没有则取第一条；
/// 2. 有内存 → 先筛「跑得动」的（`minDeviceRamMb <= ram` 且未被 `ramMbMax` 排除）；
/// 3. 候选里取 `minDeviceRamMb` 最大的那条（同等跑得动时优先高质量变体）；
/// 4. 一条都不满足 → 取门槛最低的那条，交给 UI 的机型档位提示去拦，不在这里隐藏。
List<PackageSpec> resolveVariants(List<PackageSpec> specs, {required int? ramMb}) {
  final byId = <String, List<PackageSpec>>{};
  for (final s in specs) {
    byId.putIfAbsent(s.id, () => []).add(s);
  }

  final out = <PackageSpec>[];
  for (final entry in byId.entries) {
    final variants = entry.value;
    if (variants.length == 1) {
      out.add(variants.first);
      continue;
    }
    out.add(_pickVariant(variants, ramMb));
  }

  // 保持 index 里的相对顺序（按 id 首次出现的位置），避免列表顺序抖动。
  final order = <String, int>{};
  for (var i = 0; i < specs.length; i++) {
    order.putIfAbsent(specs[i].id, () => i);
  }
  out.sort((a, b) => order[a.id]!.compareTo(order[b.id]!));
  return out;
}

PackageSpec _pickVariant(List<PackageSpec> variants, int? ramMb) {
  if (ramMb == null) {
    for (final v in variants) {
      if (v.isDefault) return v;
    }
    return variants.first;
  }

  final eligible = variants.where((v) {
    if (v.minDeviceRamMb > 0 && ramMb < v.minDeviceRamMb) return false;
    if (v.ramMbMax != null && ramMb > v.ramMbMax!) return false;
    return true;
  }).toList();

  if (eligible.isEmpty) {
    // 全都跑不动：给门槛最低的那条，让 UI 统一弹「内存不足」。
    final sorted = [...variants]..sort((a, b) => a.minDeviceRamMb.compareTo(b.minDeviceRamMb));
    return sorted.first;
  }

  eligible.sort((a, b) => b.minDeviceRamMb.compareTo(a.minDeviceRamMb));
  return eligible.first;
}
