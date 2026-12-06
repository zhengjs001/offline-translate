import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/package_index.dart';
import 'package:kunjingai_offline_translate/src/engine/package_manifest.dart';

/// 一个可控的本地 HTTP 服务：按路径返回预设响应。
class _Server {
  final HttpServer _server;
  final Map<String, String> routes;
  _Server._(this._server, this.routes) {
    _server.listen((req) async {
      final body = routes[req.uri.path];
      if (body == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(body);
      await req.response.close();
    });
  }

  static Future<_Server> start(Map<String, String> routes) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _Server._(s, routes);
  }

  Uri uri(String path) => Uri.parse('http://127.0.0.1:${_server.port}$path');
  Future<void> close() => _server.close(force: true);
}

final _shaA = 'a' * 64;
final _shaB = 'b' * 64;

String _manifest({String? files, String id = 'asr.qwen3-asr-0.6b'}) => jsonEncode({
      'packageId': id,
      'version': '1.0.0',
      'files': files == null
          ? [
              {'path': 'part-0.bin', 'size': 1024, 'sha256': _shaA},
              {'path': 'part-1.bin', 'size': 2048, 'sha256': _shaB},
            ]
          : jsonDecode(files),
    });

void main() {
  group('manifest 解析', () {
    test('正常解析：files 逐项解析、totalBytes 为各文件 size 之和', () {
      final m = PackageManifest.parse(_manifest());
      expect(m.packageId, 'asr.qwen3-asr-0.6b');
      expect(m.version, '1.0.0');
      expect(m.files.length, 2);
      expect(m.files.first.path, 'part-0.bin');
      expect(m.files.first.sha256, _shaA);
      expect(m.totalBytes, 3072);
    });

    test('files 为空 → empty', () {
      expect(
        () => PackageManifest.parse(_manifest(files: '[]')),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'empty')),
      );
    });

    test('sha256 非 64 位 hex → bad_field（避免下完才发现无法校验）', () {
      expect(
        () => PackageManifest.parse(_manifest(
          files: jsonEncode([
            {'path': 'a.bin', 'size': 1, 'sha256': 'too-short'},
          ]),
        )),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'bad_field')),
      );
    });

    test('size 非正数 → bad_field', () {
      expect(
        () => PackageManifest.parse(_manifest(
          files: jsonEncode([
            {'path': 'a.bin', 'size': 0, 'sha256': _shaA},
          ]),
        )),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'bad_field')),
      );
    });

    test('非 JSON → bad_json', () {
      expect(
        () => PackageManifest.parse('<html>404</html>'),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'bad_json')),
      );
    });

    test('round-trip：toJson → parse 后一致', () {
      final m = PackageManifest.parse(_manifest());
      final again = PackageManifest.parse(jsonEncode(m.toJson()));
      expect(again.totalBytes, m.totalBytes);
      expect(again.files.map((f) => f.path), m.files.map((f) => f.path));
    });
  });

  group('manifest 拉取', () {
    test('200 + 合法 JSON → 解析成功', () async {
      final s = await _Server.start({'/m.json': _manifest()});
      addTearDown(s.close);
      final m = await ManifestFetcher().fetch(s.uri('/m.json'));
      expect(m.totalBytes, 3072);
    });

    test('404 → http_404（不能被当成空 manifest 静默通过）', () async {
      final s = await _Server.start({});
      addTearDown(s.close);
      expect(
        () => ManifestFetcher().fetch(s.uri('/nope.json')),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'http_404')),
      );
    });

    test('连不上 → io', () async {
      // 关掉一个已经绑定过的端口，保证连接被拒。
      final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close(force: true);
      expect(
        () => ManifestFetcher().fetch(Uri.parse('http://127.0.0.1:$port/m.json')),
        throwsA(isA<PackageManifestException>()
            .having((e) => e.code, 'code', 'io')),
      );
    });
  });

  group('dev 源与 index 的路径约定', () {
    test('baseUrlOverride 把 manifestPath 直接拼到本地源地址', () {
      const spec = PackageSpec(
        id: 'asr.qwen3-asr-0.6b',
        kind: 'asr',
        variant: 'int8',
        version: '1.0.0',
        versionCode: 100,
        totalBytes: 1024,
        minDeviceRamMb: 4096,
        isDefault: true,
        priority: 1,
        manifestPath: 'packages/asr/qwen3-asr-0.6b-int8/1.0.0/manifest.json',
        sources: {
          'cn': RepoSource(repo: 'PENDING_MODELSCOPE_REPO', ref: 'v1.0.0'),
        },
      );
      const resolver = RepositoryResolver(baseUrlOverride: 'http://192.168.1.5:8080/');
      expect(
        resolver.manifestUri(spec).toString(),
        'http://192.168.1.5:8080/packages/asr/qwen3-asr-0.6b-int8/1.0.0/manifest.json',
        reason: 'tool/dev_source 的产物结构必须与这条约定一致',
      );
    });

    test('无覆盖且仓库仍是占位符 → null（UI 应提示源未配置，而不是发无效请求）', () {
      const spec = PackageSpec(
        id: 'x',
        kind: 'asr',
        variant: 'int8',
        version: '1.0.0',
        versionCode: 100,
        totalBytes: 1024,
        minDeviceRamMb: 4096,
        isDefault: true,
        priority: 1,
        manifestPath: 'p/m.json',
        sources: {'cn': RepoSource(repo: 'PENDING_MODELSCOPE_REPO', ref: 'v1')},
      );
      expect(const RepositoryResolver().manifestUri(spec), isNull);
    });

    test('海外区域没有独立源时回落到 cn 源，而不是判「源未配置」', () {
      // 历史行为：`sources[region]` 只取 overseas 那条，写的是 PENDING_HF_REPO，
      // 于是海外机型每个包都判「源未配置」—— 明明同一个源在海外也下得动。
      const spec = PackageSpec(
        id: 'x',
        kind: 'asr',
        variant: 'int8',
        version: '1.0.0',
        versionCode: 100,
        totalBytes: 1024,
        minDeviceRamMb: 4096,
        isDefault: true,
        priority: 1,
        manifestPath: 'packages/asr/x/1.0.0/manifest.json',
        sources: {
          'cn': RepoSource(repo: 'o/r', ref: 'c88e983ef53b7d387fc184611b473a946421fe1a'),
          'overseas': RepoSource(repo: 'PENDING_HF_REPO', ref: 'v1.0.0'),
        },
      );
      final uri = const RepositoryResolver(region: 'overseas').manifestUri(spec);
      expect(uri, isNotNull);
      expect(uri!.host, 'modelscope.cn', reason: '一期只有魔搭一个源，不再有 huggingface 分支');
      expect(
        uri.toString(),
        'https://modelscope.cn/models/o/r/resolve/c88e983ef53b7d387fc184611b473a946421fe1a/'
        'packages/asr/x/1.0.0/manifest.json',
        reason: 'ref 必须是 commit sha 原样拼进去，不能被解析成别的路径',
      );
    });

    test('旧 index 的 tag 字段仍能解析（字段改名 ref 的兼容）', () {
      final spec = PackageSpec.fromJson({
        'id': 'x',
        'kind': 'asr',
        'manifest': 'p/m.json',
        'sources': {
          'cn': {'repo': 'o/r', 'tag': 'master'},
        },
      });
      expect(spec.sources['cn']!.ref, 'master');
      expect(spec.sources['cn']!.isCommit, isFalse, reason: 'master 不是可复现引用');
    });
  });
}
