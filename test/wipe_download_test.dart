import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/engine/model_downloader.dart';

/// 问题 A 的回归钉子：**清缓存之后点下载，进度不能永久 0%**。
///
/// 病根：`wipeAll()` 为了「别边删边被写回来」把 `_dlSub` 取消了，
/// 但清完之后再也没有人重建它。引擎照样在下、`.part` 照样在涨，
/// `_pkgs` 却一条事件都收不到 —— 界面就永远停在 0%，直到用户杀掉重开。
///
/// 这里用一个本地 HTTP 服务真下几个字节，断言「清完还能涨、还能判完成」。
/// 注意不能用假 `bgTransfer`：那条路会把字节交给原生，测不到 `changes` 流。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late HttpServer server;
  late List<int> payload;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('wipe_dl');
    payload = List<int>.generate(8192, (i) => i % 199);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = payload.length;
      req.response.add(payload);
      req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    // 下载可能在收尾时才落盘，删目录会撞上「目录不是空的」——
    // 这是用例清理，不该让一个 IO 竞态把结论变成红。
    try {
      await tmp.delete(recursive: true);
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  /// 造一个单文件任务（不走 manifest），URL 指向本地服务。
  ModelDownloader mkDl() {
    final dl = ModelDownloader(rootDir: tmp, noticeThrottle: Duration.zero);
    dl.upsert(DlTask(
      id: 'eng-asr',
      url: Uri.parse('http://127.0.0.1:${server.port}/asr.bin'),
      sha256: sha256.convert(payload).toString(),
      totalBytes: payload.length,
    ));
    return dl;
  }

  Future<void> waitFor(AppState state, PkgStatus want) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      if (state.status('asr') == want) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('等不到 asr 变成 $want，当前 ${state.status('asr')} '
        '（${state.progress('asr').toStringAsFixed(1)}%）');
  }

  test('wipeAll 之后进度订阅必须被重建：再点下载能涨到 done', () async {
    final dl = mkDl();
    final state = AppState();
    await state.attachDownloader(dl, idMap: {'asr': 'eng-asr'});

    // 清缓存（真实入口是「我的 → 清除数据」，它先 wipeFiles 再 wipeAll）。
    await state.wipeAll();
    expect(state.status('asr'), PkgStatus.idle, reason: '清完必须回到 idle');

    // 清完立刻点下载 —— 旧代码在这里订阅已经没了，进度永远 0%。
    expect(state.startDownload('asr'), isTrue);
    await waitFor(state, PkgStatus.done);
    expect(state.progress('asr'), 100,
        reason: '订阅在，引擎的 changes 才能把 100% 送到 UI');

    await dl.dispose();
    state.dispose();
  });

  test('wipeAll 期间把下载停掉，清完之后引擎侧也不该还在跑', () async {
    final dl = mkDl();
    final state = AppState();
    await state.attachDownloader(dl, idMap: {'asr': 'eng-asr'});

    state.startDownload('asr');
    await state.wipeAll();

    // 文件被删掉后任务应该是「重来」而不是「假装已下了一半」。
    final t = dl.task('eng-asr')!;
    expect(t.state, DlState.idle);
    expect(t.receivedBytes, 0);

    await dl.dispose();
    state.dispose();
  });
}
