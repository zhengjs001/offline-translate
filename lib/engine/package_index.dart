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
  });

  static PackageSpec fromJson(Map<String, dynamic> j) {
    final src = <String, RepoSource>{};
    final rawSources = (j['sources'] as Map?)?.cast<String, dynamic>() ?? {};
    rawSources.forEach((k, v) {
      final m = (v as Map).cast<String, dynamic>();
      src[k] = RepoSource(
        repo: (m['repo'] as String?) ?? '',
        tag: (m['tag'] as String?) ?? '',
      );
    });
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
    );
  }
}

class RepoSource {
  final String repo;
  final String tag;
  const RepoSource({required this.repo, required this.tag});

  /// 仓库名是否仍是占位符（外部依赖 R8 未到位）。
  bool get isPlaceholder => repo.isEmpty || repo.startsWith('PENDING_');
}

/// 双平台源解析（03 §7.5.3 / §13.5）。
///
/// 国内走魔搭（ModelScope），海外走 HF。仓库为占位符时返回 null，
/// 表示"下载源未配置"，UI 应提示而非发起无效请求。
class RepositoryResolver {
  /// 区域：cn / overseas。
  final String region;

  /// 调试用基地址覆盖（`--dart-define=PKG_BASE_URL=http://ip:port`）。
  /// 设置后忽略仓库配置，直接把相对路径拼到该地址，便于真机联调。
  final String baseUrlOverride;

  const RepositoryResolver({this.region = 'cn', this.baseUrlOverride = ''});

  static String get _override =>
      const String.fromEnvironment('PKG_BASE_URL', defaultValue: '');

  String get effectiveOverride => baseUrlOverride.isNotEmpty ? baseUrlOverride : _override;

  /// 解析某包的 manifest 地址；源未配置返回 null。
  Uri? manifestUri(PackageSpec spec) {
    final ov = effectiveOverride;
    if (ov.isNotEmpty) {
      return Uri.parse('${_trimSlash(ov)}/${spec.manifestPath}');
    }
    final s = spec.sources[region] ?? spec.sources['cn'] ?? spec.sources['overseas'];
    if (s == null || s.isPlaceholder) return null;
    final base = region == 'overseas'
        ? 'https://huggingface.co/${s.repo}/resolve/${s.tag}/'
        : 'https://modelscope.cn/models/${s.repo}/resolve/${s.tag}/';
    return Uri.parse('$base${spec.manifestPath}');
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
    final raw = await (bundle ?? rootBundle).loadString('assets/index/stable.json');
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
