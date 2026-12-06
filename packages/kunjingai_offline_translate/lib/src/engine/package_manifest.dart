import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 资源包 manifest（03 §13.5 步骤 3）。
///
/// 一个包 = N 个文件，逐文件带 size 与 sha256；下载器按文件清单落盘，
/// 总进度由各文件字节数聚合。App 内置 index 只给 `totalBytes` 预估值，
/// 真实体积与校验值以 manifest 为准。
class ManifestFile {
  /// 相对包根路径（下发到 `<root>/<packageId>/<path>`）。
  final String path;
  final int size;
  /// hex 小写 SHA256（64 字符）。
  final String sha256;

  const ManifestFile({
    required this.path,
    required this.size,
    required this.sha256,
  });

  factory ManifestFile.fromJson(Map<String, dynamic> j) {
    final path = (j['path'] as String?)?.trim() ?? '';
    final size = (j['size'] as num?)?.toInt() ?? 0;
    final sha = (j['sha256'] as String?)?.trim().toLowerCase() ?? '';
    if (path.isEmpty) {
      throw const PackageManifestException('bad_field', 'files[].path 为空');
    }
    if (size <= 0) {
      throw PackageManifestException('bad_field', '$path 的 size 非法：$size');
    }
    if (sha.length != 64 || !_hex.hasMatch(sha)) {
      throw PackageManifestException('bad_field', '$path 的 sha256 非法：$sha');
    }
    return ManifestFile(path: path, size: size, sha256: sha);
  }

  static final _hex = RegExp(r'^[0-9a-f]{64}$');
}

/// manifest 解析 / 拉取失败的分类错误，便于 UI 给可定位提示。
class PackageManifestException implements Exception {
  /// bad_field / bad_json / http_<code> / timeout / io / empty
  final String code;
  final String message;
  const PackageManifestException(this.code, this.message);

  @override
  String toString() => 'PackageManifestException($code): $message';
}

class PackageManifest {
  final String packageId;
  final String version;
  final List<ManifestFile> files;

  const PackageManifest({
    required this.packageId,
    required this.version,
    required this.files,
  });

  /// 清单总字节数（真值，可修正 index 里的预估值）。
  int get totalBytes => files.fold(0, (sum, f) => sum + f.size);

  factory PackageManifest.fromJson(Map<String, dynamic> j) {
    final id = (j['packageId'] as String?)?.trim() ?? '';
    final version = (j['version'] as String?)?.trim() ?? '';
    final rawFiles = j['files'];
    if (id.isEmpty) {
      throw const PackageManifestException('bad_field', 'manifest 缺少 packageId');
    }
    if (rawFiles is! List || rawFiles.isEmpty) {
      throw const PackageManifestException('empty', 'manifest 的 files 为空');
    }
    final files = <ManifestFile>[];
    for (final raw in rawFiles) {
      if (raw is! Map) {
        throw const PackageManifestException('bad_field', 'files[] 不是对象');
      }
      files.add(ManifestFile.fromJson(raw.cast<String, dynamic>()));
    }
    return PackageManifest(packageId: id, version: version, files: files);
  }

  /// 从字符串解析，便于测试与本地缓存复用。
  factory PackageManifest.parse(String text) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (e) {
      throw PackageManifestException('bad_json', 'JSON 解析失败：$e');
    }
    if (decoded is! Map) {
      throw const PackageManifestException('bad_json', 'manifest 顶层不是对象');
    }
    return PackageManifest.fromJson(decoded.cast<String, dynamic>());
  }

  Map<String, dynamic> toJson() => {
        'packageId': packageId,
        'version': version,
        'files': [
          for (final f in files)
            {'path': f.path, 'size': f.size, 'sha256': f.sha256},
        ],
      };
}

/// 拉取 manifest。只做 HTTP + 解析，不落盘、不重试
/// （重试由上层下载器负责，避免两处各写一套）。
class ManifestFetcher {
  final HttpClient? client;
  final Duration timeout;

  ManifestFetcher({this.client, this.timeout = const Duration(seconds: 15)});

  Future<PackageManifest> fetch(Uri uri) async {
    final owned = client == null ? HttpClient() : null;
    final http = client ?? owned!;
    http.connectionTimeout = timeout;
    try {
      final req = await http
          .getUrl(uri)
          .timeout(timeout)
          .catchError((Object e) => throw PackageManifestException('io', '$e'));
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        throw PackageManifestException(
          'http_${resp.statusCode}',
          'manifest 请求失败：HTTP ${resp.statusCode}',
        );
      }
      final text = await resp.transform(utf8.decoder).join().timeout(timeout);
      return PackageManifest.parse(text);
    } on PackageManifestException {
      rethrow;
    } on TimeoutException {
      throw const PackageManifestException('timeout', 'manifest 请求超时');
    } catch (e) {
      throw PackageManifestException('io', '$e');
    } finally {
      owned?.close(force: true);
    }
  }
}
