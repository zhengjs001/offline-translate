import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../core/diag.dart';
import '../core/download_foreground.dart';
import 'native_bg_transfer.dart';
import 'package_manifest.dart';
import 'package_unpacker.dart';

/// 下载任务状态（与 UI 的 PkgStatus 语义对齐，但这里是引擎内部状态）。
enum DlState { idle, downloading, paused, verifying, done, failed }

/// 「检查更新」按钮的本地完整性校验结果（03 §7.5.4 / TC-RS-09/10/15）。
///
/// 内置 index 随 App 发版，远端没有可变索引可比对，所以「检查更新」的真实语义
/// 是：确认 index 指向的文件在本地是否齐全、是否被损坏，**不发现远端新版本**。
enum PackageIntegrity {
  /// 没有可校验的任务 / 校验信息（桩模式、未配源、任务未完成）。
  unknown,
  /// 齐全且 SHA256 一致。
  ok,
  /// 有文件缺失。
  missing,
  /// 文件在，但体积或 SHA256 不符。
  damaged,
}

/// 包内单个文件（来自 manifest 的 `files[]`）。
///
/// 真实资源包是「一个包 = N 个文件」，每个文件独立 `.part`、独立 SHA256，
/// 续传粒度到文件级：已完成的文件不会因为另一个文件断了而重下。
class DlFile {
  /// 相对包根路径，同时用于拼 URL（相对 manifest 地址）与落盘（相对包目录）。
  final String path;
  final int size;
  final String sha256;

  const DlFile({required this.path, required this.size, required this.sha256});

  Map<String, dynamic> toJson() => {'path': path, 'size': size, 'sha256': sha256};

  static DlFile fromJson(Map<String, dynamic> j) => DlFile(
        path: j['path'] as String,
        size: (j['size'] as num?)?.toInt() ?? 0,
        sha256: (j['sha256'] as String?) ?? '',
      );
}

/// 下载任务：持久化到本地 JSON，支持启动恢复。
class DlTask {
  final String id;
  /// manifest 地址（多文件包）或文件直链（单文件包）。
  final Uri url;
  /// 期望的整包 SHA256（hex 小写）；为空则跳过校验。仅单文件包使用。
  final String? sha256;
  /// 期望总字节数（来自 manifest `files[].size` 求和）；0 表示未知。
  /// 非 final：服务端 Content-Range 的 total 可能修正它。
  int totalBytes;
  DlState state;
  /// 已落盘字节数（含已写入 .part 的部分）。
  int receivedBytes;
  /// 若失败，记录错误码：range / sha / io / http_<code> / manifest_<code>。
  String? error;
  /// 包内文件清单；为空表示「尚未拉 manifest」（多文件包在 start 时才拉）。
  List<DlFile> files;

  /// 上次是被强杀 / 崩溃打断的，而不是用户主动暂停。
  ///
  /// 只影响 UI 文案（「上次中断（已下 62%），点继续」vs「已暂停」），不影响续传
  /// 本身 —— 两种态的续传路径完全一样。用户自己按暂停后不该看到「上次中断」。
  bool interrupted;

  /// 上一轮是**因错误归位**的（断网 / 校验失败 / 源不可用），不是用户按的暂停。
  ///
  /// 与 [interrupted] 的区别只在文案：中断是「上次被杀」，失败是「刚试过，没成」。
  /// 用户看到的话术不同 —— 「外面网络抖了一下」比「上次中断」更能解释刚才发生了什么。
  ///
  /// **它不影响自动续传**：自动续的判据是 [pausedByUser]，两者都会自动续。
  bool failedOnce;

  /// 用户**亲手按的暂停**。
  ///
  /// 这是「绝不自动续」的唯一依据（Q-3'）：网络恢复、回前台、推送唤醒都不能把
  /// 它拉起来，只有用户点「继续」才会清掉。缺了这个标记，`paused` 一个态既表示
  /// 「他要停」又表示「网断了」，自动续必然踩到前者。
  bool pausedByUser;

  DlTask({
    required this.id,
    required this.url,
    required this.sha256,
    required this.totalBytes,
    this.state = DlState.idle,
    this.receivedBytes = 0,
    this.error,
    this.interrupted = false,
    this.failedOnce = false,
    this.pausedByUser = false,
    List<DlFile> files = const [],
  }) : files = List<DlFile>.of(files);


  /// 是否多文件包（已解析出文件清单）。
  bool get isMultiFile => files.isNotEmpty;

  double get progress {
    if (totalBytes <= 0) return state == DlState.done ? 1 : 0;
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url.toString(),
        'sha256': sha256,
        'totalBytes': totalBytes,
        'state': state.name,
        'receivedBytes': receivedBytes,
        'error': error,
        if (interrupted) 'interrupted': true,
        // 这两个标记必须落盘：冷启动后「用户暂停」与「网络失败」还要分得开，
        // 否则杀进程再进来，用户按过的暂停会被当成网络中断自动续上（Q-3'）。
        if (failedOnce) 'failedOnce': true,
        if (pausedByUser) 'pausedByUser': true,
        if (files.isNotEmpty) 'files': files.map((f) => f.toJson()).toList(),
      };

  /// 不可变快照：流是异步投递的，必须按发射时刻的状态拷贝，
  /// 否则订阅方会读到被后续修改过的同一对象（status 与磁盘不一致）。
  DlTask copy() => DlTask(
        id: id,
        url: url,
        sha256: sha256,
        totalBytes: totalBytes,
        state: state,
        receivedBytes: receivedBytes,
        error: error,
        interrupted: interrupted,
        failedOnce: failedOnce,
        pausedByUser: pausedByUser,
        files: files,
      );


  static DlTask fromJson(Map<String, dynamic> j) => DlTask(
        id: j['id'] as String,
        url: Uri.parse(j['url'] as String),
        sha256: j['sha256'] as String?,
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
        state: DlState.values.firstWhere(
          (s) => s.name == j['state'],
          orElse: () => DlState.idle,
        ),
        receivedBytes: (j['receivedBytes'] as num?)?.toInt() ?? 0,
        error: j['error'] as String?,
        interrupted: j['interrupted'] == true,
        failedOnce: j['failedOnce'] == true,
        pausedByUser: j['pausedByUser'] == true,
        files: ((j['files'] as List?) ?? const [])
            .map((e) => DlFile.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
      );
}

/// 资源包下载引擎（W8）。
///
/// 能力：
/// - HTTP Range 断点续传（`.part` 已有字节直接续）
/// - 流式 SHA256（边下边算，不整包进内存）
/// - 临时 `.part` 写满并校验通过后 `rename` 原子落盘
/// - 任务状态持久化（`_tasks.json`），启动时恢复：活跃态降级为 paused
///
/// 下载保活的输出端：把「现在到底在不在收字节」送到系统通知 / 前台服务。
///
/// 抽成接口是为了可测 —— 真实实现要跨平台通道、依赖 Android 前台服务，
/// 单测里没法起；注入一个记录用的假实现，就能断言「什么时候推、推了什么」。
abstract class DownloadNoticeSink {
  Future<void> sync({required String text, int done, int total});
  Future<void> stop();
}

/// 默认实现：转给真机前台服务（`DownloadForeground`）。桌面端自动空转。
class SystemDownloadNoticeSink implements DownloadNoticeSink {
  const SystemDownloadNoticeSink();

  @override
  Future<void> sync({required String text, int done = -1, int total = -1}) =>
      DownloadForeground.sync(text: text, done: done, total: total);

  @override
  Future<void> stop() => DownloadForeground.stop();
}

/// 设计为可注入 [Directory] 与 [HttpClient]，便于用本地 HTTP 服务做端到端测试。
class ModelDownloader {
  ModelDownloader({
    required this.rootDir,
    HttpClient? client,
    ManifestFetcher? manifestFetcher,
    DownloadNoticeSink? noticeSink,
    NativeBgTransfer? bgTransfer,
    this.noticeThrottle = const Duration(milliseconds: 700),
    this.stallTimeout = const Duration(seconds: 30),
    this.bgStallTimeout = const Duration(minutes: 5),
    this.finalizeTimeout = const Duration(seconds: 180),
    this.stagnantTimeout = const Duration(seconds: 45),
    this.tailStagnantTimeout = const Duration(seconds: 5),
    this.watchdogLifetime = const Duration(minutes: 90),
    this.maxRetries = 5,
    this.autoRetryIndefinitely = false,
  })  : _client = client ??
            (HttpClient()..connectionTimeout = connectTimeout),
        _fetcher = manifestFetcher ?? ManifestFetcher(client: client),
        _noticeSink = noticeSink ?? const SystemDownloadNoticeSink(),
        _bg = bgTransfer;

  /// **已删除：前台 / 后台不再决定传输路线（A+）。**
  ///
  /// 旧版按「前台走 `HttpClient`、后台才交给原生」分流，理由是后台会话会被
  /// 系统节流。但真机 16 分钟重测证明这条路整体不通：前台发起的所有文件都走了
  /// `HttpClient`，用户一锁屏、Dart isolate 一冻，传输就地停摆，`BgSession`
  /// 一次都没被用上（见 17 号文档 2.4 节）。
  ///
  /// 现在只要注入了 [NativeBgTransfer]，**无论前后台**都把整批文件交给系统
  /// 后台会话。速度上的让步换「锁屏也能下完」，这是用户明确要的取舍。

  /// 模型落盘根目录（App 私有目录）。
  final Directory rootDir;
  final HttpClient _client;
  final ManifestFetcher _fetcher;
  final DownloadNoticeSink _noticeSink;

  /// iOS 后台传输（M2b）。**只有 iOS 注入**，其它平台为 null，走原 `HttpClient`。
  ///
  /// 为什么抽成「整包交给原生」而不是「把 HttpClient 的 chunk 转给原生」：
  /// iOS 的后台会话是系统守护进程在跑，App 挂起后 Dart isolate 是冻住的，
  /// 根本没有 chunk 可转 —— 想让 450 MB 在后台下完，传输必须整体在原生侧。
  final NativeBgTransfer? _bg;

  /// 往前台服务推状态的最小间隔。
  ///
  /// `_emit` 每收一个网络 chunk 都会走，一秒可能几十次，跨进程 IPC 撑不住，
  /// 所以默认 700ms 一推。测试里传 [Duration.zero] 关掉节流才好断言每一步。
  final Duration noticeThrottle;

  /// 连接超时：DNS / TCP / TLS 都必须在这么久内完成。
  ///
  /// `HttpClient` 默认 **没有**这一项，连不上时会一直等到系统 TCP 超时
  /// （部分网络下长达两分钟），用户看到的就是「点了下载毫无反应」。
  static const Duration connectTimeout = Duration(seconds: 20);

  /// 这个体积以下的文件，连浅校验也要比 SHA256（大文件仍只比大小）。
  ///
  /// 起因：Kokoro 中文包 1.0.1 只换了 `voice.npy`（512 KB），尺寸与 1.0.0
  /// **完全相同**。按「大小对得上就算完好」的旧规则，老用户冷启动判 ok、
  /// 点下载也被按 size 跳过 —— 新音色永远到不了手上。
  ///
  /// 1 MB 以内算一遍哈希是毫秒级，挂在首屏对账上无感；917 MB 的 ASR 包仍走
  /// 「存在 + 大小」，不会让启动多花十几秒。
  static const int inlineHashLimit = 1 << 20;

  /// 断流判定：连续这么久收不到任何字节，就认为这条连接已经死了。
  ///
  /// `HttpClient` 默认 **没有读超时**。服务器 / 代理 / CDN 边缘静默丢弃
  /// 连接时，`await for (resp)` 会永久挂起：不抛错、不结束、任务永远停在
  /// `downloading`，前台服务通知也一直挂着 —— 真机上就是「进度一直 0%」，
  /// 除了手动取消没有任何出口。
  final Duration stallTimeout;

  /// 后台会话路线（iOS）的停滞阈值，**只记账不打断**。
  ///
  /// 为什么不能复用 [stallTimeout]：那条 30 秒的判定是为前台 `HttpClient`
  /// 写的，它的补救动作是「cancel + 重投」，而那条路有 `.part` + Range，
  /// 重投真的是续传。`URLSessionConfiguration.background` **没有 Range**，
  /// 重投 = 从 0 开始 —— 30 秒一轮等于每轮把已下的十几 MB 扔掉重来，900 MB
  /// 的文件永远下不完（20 号问题 C，真机 diag.log 里
  /// `24.0% → 24.8% → 24.9%` 那个循环）。
  ///
  /// 所以后台路线超过阈值只落一行日志，任务交给系统继续跑；真失败仍由
  /// `didCompleteWithError` → `ev.state != done` 分支处理（[maxRetries] 次整文件重下）。
  final Duration bgStallTimeout;

  /// 收尾看门狗：字节数已到 total、状态却一直停在 downloading 的最长容忍时间。
  ///
  /// 正常收尾（SHA + 解包 + 清旧图）实测 30 s ~ 2 min；超过这个窗口仍不结算，
  /// 界面会一直显示「校验中…」，用户看到的就是「卡在 100%」（12-12 用户反馈）。
  /// 到点后按磁盘真值强制结算，或归位 paused 让用户能取消 / 续传。
  final Duration finalizeTimeout;

  /// 进度停滞阈值（P18）：未满格但进度这么久没涨，就主动向原生对账一次。
  ///
  /// 专治「MT 卡 99%（510/517 MB）」：单大文件占进度尾部（`model_int4.onnx.data`
  /// 占 98.6%）时，最后一条完成事件丢了以后，[`_bytesOnDisk`] 数不到系统临时
  /// 目录的字节、[`_watchFinalize`] 又只在满格才结算 —— 整条链路没有任何一处
  /// 会主动问系统「那 7 MB 下完没」。此阈值到点后调 [`reconcileNative`] 拉真值。
  ///
  /// 为什么是 45 秒：正常下载 5 秒粒度下进度持续在涨，45 秒不动已明显异常；
  /// 又远小于 [`finalizeTimeout`]（180 秒），能在用户放弃前自愈。弱网下若真
  /// 只是慢，对账也不会误判（`reconcileNative` 只增不减、且不直接判终态）。
  final Duration stagnantTimeout;

  /// 高进度档的停滞阈值（P22）：进度 ≥95% 时用它替代 [stagnantTimeout]。
  ///
  /// 现场：K80 上 TTS / MT 都出现「卡在 99%，十几秒到四十几秒后自己好了」。
  /// 卡的是最后那个大文件的完成事件丢了，而唯一的主动对账要等满 45 秒 ——
  /// 用户看到的就是这段空等（TTS 日志 18:57:05.623 触发、18:57:06.020 结算，
  /// 45 秒里 44.6 秒纯等）。
  ///
  /// 为什么是 5 秒：与 [_watchFinalize] 的 tick 相同，命中落在停住后的第一个
  /// tick 上，实测停顿 5~10 秒；再小也不会更快（tick 不会更密），只是多调通道。
  /// 为什么不看齐 45 秒：≥95% 时「等」和「立刻问一次原生」代价相同 —— 对账只读
  /// 快照、只增不减，结算仍要过 [_allFilesIntact] 内容校验，不存在误判终态。
  ///
  /// 只在 ≥95% 生效：慢网真在下的区间（比如 40%）不做无用功。
  final Duration tailStagnantTimeout;

  /// 收尾看门狗的**寿命上限**（P21）。
  ///
  /// 旧实现写死 `for (i = 0; i < 60; i++)` × 5 秒 = **5 分钟**，跑完就 return，
  /// 而全项目只有 [`start`] 一处会启动它 —— 于是「下载超过 5 分钟」的任务，后半程
  /// 既没有「停滞 45 秒对账」，也没有「满格结算」兜底，卡在 97% 只能人工点继续。
  ///
  /// K80 实测（23 号文档第 33 章）：TTS 430 MB 跑十几分钟，17:37:48 起的那一轮
  /// 在 17:42:48 看门狗退场，之后 6 分钟零日志、零自救；同一次实验里另一轮
  /// （17:43:51 起）因为有看门狗，17:45:39 的「进度停滞」对账把 19 个文件全部
  /// 搬完收工 —— 差别就在看门狗还活没活着。
  ///
  /// 为什么是 90 分钟：1.7 GB 全量在 500 KB/s 下约 57 分钟，留一倍余量；到点
  /// 退场只是不再兜底，任务本身不受影响（用户仍可暂停 / 继续）。
  final Duration watchdogLifetime;

  /// 断流后自动续传重试的次数（**不含首次**）。
  ///
  /// 1.1 GB 的包在弱网 / VPN 下很难一次下完；每次重试都从 `.part` 已有
  /// 字节继续，不会让已下的几百 MB 白费。
  ///
  /// 默认 **5 次**（共 6 次尝试，退避 1/2/4/8/16 s ≈ 31 秒）。原来的 2 次配
  /// 1/2 秒等于总窗口只有 3 秒：电梯里、地铁过隧道、锁屏瞬间切网这类几十秒的
  /// 抖动全被判成失败，用户回来看到的就是「点下载没反应 / 进度倒退」。
  ///
  /// 为什么不无限：无限重试会让「失败」这个状态永远不到达，而「继续」按钮只挂在
  /// `paused` 上 —— 卡片会永远转圈、永远没有继续按钮，与用户要的正好相反。
  /// 每轮有限 + 自动续（网络恢复 / 回前台重新起一轮），效果上等于「不会放弃」。
  final int maxRetries;

  /// 系统失败后是否**无限自动重试**直到完成（前提：不是用户主动暂停）。
  ///
  /// 用户 2026-12-14 明确要求：「不要有暂停的状态，一定要让它持续下载下去」。
  /// 所以把旧的「重试用尽 → 归位 paused 等人点继续」改成「归位后立即退避重排
  /// 一轮」，界面不出现「继续」按钮。唯一例外是 [DlTask.pausedByUser]：
  /// 用户亲手按的暂停绝不被自动拉起（Q-3'，避免移动数据偷跑）。
  ///
  /// 默认**关**（保持既有测试/SDK 嵌入方的归位契约不变）；生产 App 在
  /// `kunjingai_translate_kit.dart` 里显式传 true 开启。
  final bool autoRetryIndefinitely;

  /// 第 [attempt] 次重试前等多久：1、2、4、8、16 秒（封顶 16 s）。
  ///
  /// 指数而非线性：抖动通常是「几秒内回来」，一秒一档既够快又不会把每次
  /// 失败都变成一次打满的重试风暴。封顶是为了让「真断网」尽快落到
  /// `paused`，把控制权交回用户（点继续 / 等网络恢复）。
  static Duration retryBackoff(int attempt) {
    final secs = 1 << (attempt.clamp(0, 4)); // 1,2,4,8,16
    return Duration(seconds: secs);
  }

  /// 第 [attempt] 次**自动重试**前等多久：1/2/4/8/16/30/30…秒（封顶 30 s）。
  ///
  /// 与 [retryBackoff] 的区别：这一条是「整轮都失败了、准备再起一轮」，退避
  /// 要比「单个文件断流重试」更长，避免真断网时每 16 秒空转一次。封顶 30 秒
  /// 是「持续下载」与「不烧电/不刷屏」的平衡——恢复网络后最多等 30 秒即续上。
  static Duration autoRetryBackoff(int attempt) {
    if (attempt >= 5) return const Duration(seconds: 30);
    return Duration(seconds: 1 << attempt); // 1,2,4,8,16
  }

  /// 通知文案构建钩子。
  ///
  /// 引擎层不知道 UI 语言与产品话术（"正在下载语音识别模型" vs "Downloading"），
  /// 由 `AppState` 注入；没注入时退回中文通用文案，保证下载功能本身无依赖。
  ///
  /// 入参：正在下载的任务 id 列表、聚合已完成字节、聚合总字节。
  String Function(List<String> activeIds, int done, int total)? noticeBuilder;

  /// 上次往前台服务推状态的时间（节流用）。`_emit` 每收一个 chunk 都会走，
  /// 一秒可能几十次，跨进程 IPC 撑不住。
  DateTime? _fgLast;

  final Map<String, DlTask> _tasks = {};
  final Map<String, _Runner> _runners = {};

  /// 100% 即时结算的在途标记（按包 id）。
  ///
  /// 进度事件、回前台对账、收尾看门狗三条路都会调 `_settleIfFull()`；
  /// 没有这个闸，同一次结算会并发跑三遍 `_bytesOnDisk()` 与 `_completeMulti()`。
  final Set<String> _fullSettling = <String>{};

  /// P18 停滞对账的在途标记：多包同时停滞时，同一个 tick 只打一次原生通道。
  ///
  /// `reconcileNative()` 本身是「全包对账」，一次调用就覆盖所有任务，
  /// 若每个包的 watcher 各调一次，同一秒会连打 N 次 MethodChannel。
  bool _stagnationReconciling = false;

  /// 「满格但内容不全」时主动对账的限频表（按包 id）。
  ///
  /// 缺文件会让 `intact` 一直为 false，若每次都直接 `reconcileNative()`
  /// 就变成每秒一次通道往返。8 秒一次足够覆盖「ticker 兜底搬运要几秒」
  /// 这个自愈窗口，又不会把坏包拖成事件风暴。
  final Map<String, DateTime> _shortReconcileAt = <String, DateTime>{};

  /// 收尾看门狗的代次（按包 id）。每次 `start()` 递增，旧 watcher 自己退场。
  ///
  /// K80 真机 diag.log 出现过同一时刻两条 `收尾超时` 日志：上一轮 watcher
  /// 没退干净，和新一轮一起结算。靠 `runner.cancelled` 不够——暂停 / 恢复
  /// 的时序里旧 runner 可能还没被标 cancelled。
  final Map<String, int> _watchGen = {};

  /// 自动重试的连续次数（按包 id）。成功 / 用户暂停 / 取消时清零。
  ///
  /// 用于 [autoRetryBackoff] 的退避递增；不设上限（用户要「持续下载」）。
  final Map<String, int> _autoRetryCounts = {};

  /// 自动重试的代次（按包 id）。每次 [start] / [pause] / [cancel] 递增，
  /// 让「排队中的延迟重试」在任务状态变化后自动作废，不会把用户暂停的包拉起。
  final Map<String, int> _autoRetryGen = {};

  /// 是否已销毁。延迟重试回调用它兜底，避免对已关闭的 stream 继续推送。
  bool _disposed = false;

  /// 正在进行的「原生保字节式暂停」（按包 id）。
  ///
  /// 原生拷前缀是异步的，`start()` 必须等它收尾再投递，否则会把没写完的
  /// `.keep` 当残片删掉 —— 表现就是「快按暂停又按继续，进度还是归零」。
  final Map<String, Future<Map<String, int>>> _pausing = {};
  final StreamController<DlTask> _changes = StreamController<DlTask>.broadcast();

  /// 状态变更流；UI 订阅后据 progress/state 刷新。
  Stream<DlTask> get changes => _changes.stream;

  DlTask? task(String id) => _tasks[id];
  List<DlTask> get tasks => List.unmodifiable(_tasks.values);

  /// 校验已落盘的包是否齐全、未被损坏。
  ///
  /// 多文件包**先静默刷新一次远端 manifest** 再校验：服务端换包后（比如 ASR
  /// 这次多了 `token_embedding.bin`），本地缓存的旧清单查不出任何问题，用户会
  /// 一直停在「占用 767 MB」却一跑就失败。刷新失败（离线 / 服务端抖动）退回
  /// 本地清单，不让断网的用户连「检查更新」都点不动。
  ///
  /// [deep] 为 false 时**不算 SHA256**，只比「文件在不在 + 大小对不对」。
  /// 冷启动对账必须用浅校验：917 MB 的 ASR 包全量哈希要十几秒，放在启动路径上
  /// 等于卡死首屏；而「缺文件」和「大小不符」这两种最常见的坏态已经能查出来。
  /// 用户主动点「检查更新」才走深校验。
  ///
  /// 单文件包比对 `<root>/<id>.bin`。只有 done 态才有校验意义，其余返回 [unknown]。
  Future<PackageIntegrity> verify(String id, {bool deep = true}) async {
    final t = _tasks[id];
    if (t == null || t.state != DlState.done) return PackageIntegrity.unknown;

    if (t.isMultiFile) {
      await _refreshManifest(t);
      if (t.files.isEmpty) return PackageIntegrity.unknown;
      // 压缩包（*.xz）解压后已删除，manifest 里登记的名字因此「不存在」。
      // 认解压清单才能把「已解压」和「真的缺文件」区分开。
      final unpacked = await PackageUnpacker.readMarker(dirFor(id));
      var anyMissing = false;
      for (final f in t.files) {
        final file = fileOf(id, f.path);
        if (!await file.exists()) {
          if (await _unpackedOk(id, f.path, unpacked)) continue;
          anyMissing = true;
          continue;
        }
        if (f.size > 0 && await file.length() != f.size) {
          return PackageIntegrity.damaged;
        }
        // 深校验全量比哈希；浅校验只对小文件比（见 [inlineHashLimit]）。
        // 换音色这类「尺寸不变、内容变了」的更新只有哈希能发现。
        if (f.sha256.isNotEmpty &&
            (deep || f.size <= inlineHashLimit) &&
            !await _shaMatches(file, f.sha256)) {
          return PackageIntegrity.damaged;
        }
      }
      if (anyMissing) return PackageIntegrity.missing;
      if (!t.files.any((f) => f.sha256.isNotEmpty || f.size > 0)) {
        return PackageIntegrity.unknown;
      }
      return PackageIntegrity.ok;
    }

    final file = fileFor(id);
    if (!await file.exists()) return PackageIntegrity.missing;
    final hasCheck = (t.sha256?.isNotEmpty ?? false) || t.totalBytes > 0;
    if (!hasCheck) return PackageIntegrity.unknown;
    if (t.totalBytes > 0 && await file.length() != t.totalBytes) {
      return PackageIntegrity.damaged;
    }
    final expect = t.sha256;
    if (deep && expect != null && expect.isNotEmpty && !await _shaMatches(file, expect)) {
      return PackageIntegrity.damaged;
    }
    return PackageIntegrity.ok;
  }

  /// 把任务退回 idle，**但不删任何文件**。
  ///
  /// 给启动对账用：发现包不完整时既要让「下载」按钮马上可点（[start] 对 done 态
  /// 直接 return，不重置就点不动），又要保住已经落盘完好的文件 —— [_runMulti]
  /// 会按「大小对得上就跳过」续传，917 MB 的旧包通常只需补缺的那一百多 MB。
  /// 要连文件一起删的语义是 [remove]。
  void invalidate(String id) {
    final t = _tasks[id];
    if (t == null || t.state == DlState.idle) return;
    _runners[id]?.cancelled = true;
    t.state = DlState.idle;
    t.receivedBytes = 0;
    t.error = null;
    t.interrupted = false;
    t.failedOnce = false;
    t.pausedByUser = false;
    _emit(t);
    unawaited(_persist());
  }

  /// 流式比对文件 SHA256：1.2 GB 权重不能整包读进内存。
  Future<bool> _shaMatches(File file, String expect) async {
    final sink = _DigestSink();
    final input = sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return sink.value?.toString().toLowerCase() == expect.toLowerCase();
  }

  /// 落盘文件是否仍与清单一致：小文件比 SHA256，大文件只认大小。
  ///
  /// 单独立出来是因为三个地方（冷启动对账、状态恢复、下载跳过）都必须用同一
  /// 套判据，否则会出现「对账判它坏了、下载又按 size 跳过」这种永远修不好的死循环。
  Future<bool> _contentMatches(File f, DlFile spec) async {
    if (spec.sha256.isEmpty) return true;
    if (spec.size > inlineHashLimit) return true;
    return _shaMatches(f, spec.sha256);
  }

  /// 压缩包是否已解压到位（清单里有记录，且解出来的文件对得上）。
  ///
  /// 主判据是大小：xz 容器自带 CRC64，`PackageUnpacker` 只在解码成功后才写
  /// 清单，所以「清单有记录 + 产物够大」已经足够可信。
  ///
  /// 例外是 [inlineHashLimit] 以内的小文件 —— 解压产物同样可能「尺寸不变、
  /// 内容变了」，那种情况只能靠哈希识别。
  Future<bool> _unpackedOk(
    String id,
    String compressedPath,
    Map<String, UnpackedEntry> unpacked,
  ) async {
    final up = unpacked[compressedPath];
    if (up == null || up.path.isEmpty) return false;
    final out = fileOf(id, up.path);
    if (!await out.exists()) return false;
    if (up.size > 0 && await out.length() != up.size) return false;
    if (up.size > 0 &&
        up.size <= inlineHashLimit &&
        up.sha256.isNotEmpty &&
        !await _shaMatches(out, up.sha256)) {
      return false;
    }
    return true;
  }

  File get _tasksFile => File('${rootDir.path}/_tasks.json');

  /// 最终文件路径（校验通过后才存在）。单文件包：`<root>/<id>.bin`。
  File fileFor(String id) => File('${rootDir.path}/$id.bin');

  /// 临时分片路径。单文件包：`<root>/<id>.part`。
  File partFor(String id) => File('${rootDir.path}/$id.part');

  /// 多文件包的包目录：`<root>/<id>/`。
  Directory dirFor(String id) => Directory('${rootDir.path}/$id');

  /// 多文件包内某文件的最终路径：`<root>/<id>/<path>`。
  File fileOf(String id, String path) => File('${dirFor(id).path}/$path');

  /// 多文件包内某文件的临时分片：`<root>/<id>/<path>.part`。
  File partOf(String id, String path) => File('${fileOf(id, path).path}.part');

  /// 加载持久化任务；进行中 / 校验中的任务恢复为 paused，等待用户续传。
  Future<void> restore() async {
    if (!await rootDir.exists()) {
      await rootDir.create(recursive: true);
    }
    if (!await _tasksFile.exists()) return;
    try {
      final raw = await _tasksFile.readAsString();
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      for (final j in list) {
        final t = DlTask.fromJson(j);
        // 升级保护：main 启动时已用当前 index 的源 upsert 了同 id 任务（魔搭 URL）。
        // 持久化文件里可能是旧源——典型是开发期 PKG_BASE_URL 指向的本地测试服务
        // （http://192.168.x.x:8080）。旧 URL 一旦被 restore 整体写回，从旧版本
        // 升级的用户就会永久请求已失效地址，点下载立刻 failed、UI 退回 idle。
        // 源不同就丢弃这份旧运行态，保留 upsert 的新定义；磁盘上已落盘的文件
        // 仍在，下次下载按磁盘真值跳过完整文件 / 续传分片，不会重复下载。
        final current = _tasks[t.id];
        if (current != null && current.url != t.url) {
          continue;
        }
        // 崩溃 / 杀进程留下的活跃态，恢复为可续传的 paused。
        // 顺手打上 interrupted：UI 要能区分「用户暂停」和「上次被杀了」——
        // 后者不主动点一下永远不会继续，文案得催他。
        if (t.state == DlState.downloading || t.state == DlState.verifying) {
          t.state = DlState.paused;
          t.interrupted = true;
        }
        // 老版本把「失败」直接写成 `failed`（磁盘上可能还留着）：读到就归位成
        // 可续传的 paused，否则从旧版升级上来的人看到的是「下载」按钮，
        // 而不是「继续」——那正是 23 号问题 A 的界面表现。
        if (t.state == DlState.failed) {
          t.state = DlState.paused;
          t.failedOnce = true;
          t.interrupted = true;
        }
        // 最终文件在则视为完成（防御：状态文件与磁盘不一致）。
        if (t.isMultiFile) {
          final unpacked = await PackageUnpacker.readMarker(dirFor(t.id));
          var allPresent = true;
          for (final f in t.files) {
            final ff = fileOf(t.id, f.path);
            // 大小对得上还不够：清单里的 sha256 变了（换音色）就说明要重下。
            if (await ff.exists() &&
                await ff.length() == f.size &&
                await _contentMatches(ff, f)) {
              continue;
            }
            // 已解压：压缩包按设计被删掉了，别把包判成未完成倒回 idle ——
            // 那会让用户重下 78 MB。
            if (await _unpackedOk(t.id, f.path, unpacked)) continue;
            allPresent = false;
            break;
          }
          if (allPresent) {
            t.state = DlState.done;
            t.receivedBytes = t.totalBytes;
          }
        } else if (await fileFor(t.id).exists()) {
          t.state = DlState.done;
          t.receivedBytes = t.totalBytes;
        }
        // 磁盘真值校正：状态文件里的 receivedBytes 会落后于分片实际大小
        // （persist 有节流），不校正会让重启后的百分比明显偏低。
        //
        // **例外：iOS 后台下载**。它的字节写进的是系统侧的临时文件，磁盘上
        // 阶段只有一个空目录，校正会把「已下 62%」抹成 0 —— 那正是要展示给
        // 用户看的数字。真实进度由 [reconcileNative] 从原生快照补。
        final fromSystem = _bg != null && t.isMultiFile && t.interrupted;
        if (t.state != DlState.done && !fromSystem) {
          final onDisk = await _bytesOnDisk(t);
          // **续传前缀不在包目录里**：暂停时被拷到原生临时目录的 `.keep`，
          // `_bytesOnDisk` 数不到它。不加回来，重启后一个「已下 32%」的暂停包
          // 会显示成 0%（2026-12-12 K80 实测）。
          final kept = await _keptBytesOf(t);
          final shown = onDisk + kept;
          t.receivedBytes =
              (t.totalBytes > 0 && shown > t.totalBytes) ? t.totalBytes : shown;
          // 分片被系统清理 / 用户清缓存：别再假装还留着断点。
          if (shown <= 0 && t.state == DlState.paused) {
            t.state = DlState.idle;
            t.interrupted = false;
            t.failedOnce = false;
            // 注意不清 `pausedByUser`：用户按过暂停这件事与字节是否还在无关，
            // 而 idle 态本来就不会自动续，清不清都不影响行为，留着更诚实。
          }
        }
        _tasks[t.id] = t;
      }
    } catch (_) {
      // 损坏的持久化文件：丢弃，从空开始；不阻塞启动。
    }
  }

  /// 暂停时被拷到原生临时目录的 `.keep` 字节（`restore` 的进度校正用）。
  ///
  /// ⚠️ **只数 `.keep`，不要加上 `.part`**：`.part` 已经由 [_bytesOnDisk] 算进
  /// `onDisk`，两边都加会重复计（12-12 实测：40 KB + 15 KB 的现场显示成 70 KB，
  /// `test/downloader_test.dart`「进度以磁盘真值为准」当场抓住）。两处相加见
  /// `restore()` 的 `shown = onDisk + kept`。
  Future<int> _keptBytesOf(DlTask t) async {
    final bg = _bg;
    if (bg == null || !t.isMultiFile) return 0;
    try {
      final m = await bg.offsets();
      var s = 0;
      for (final f in t.files) {
        s += m[NativeBgTransfer.fileId(t.id, f.path)] ?? 0;
      }
      return s;
    } catch (_) {
      return 0;
    }
  }

  /// 用原生快照对账（M2b，只在 iOS 有原生传输时有效）。
  ///
  /// 两个时机调：冷启动 [restore] 之后、App 回到前台。后台期间 Dart isolate
  /// 是冻住的，它记的字节数一定落后；而原生那边可能已经下完、甚至已经把文件
  /// 搬到目标路径。不拉这一次，界面就会一直停在切后台那一刻的百分比。
  ///
  /// **只补进度、不改终态**：包算不算下完要过 Dart 的 SHA 校验 + 解包，
  /// 这里只把数字对齐，收尾仍交给 [start]。
  Future<void> reconcileNative() async {
    final bg = _bg;
    if (bg == null) {
      unawaited(diagLog('[dl] 对账跳过：没有原生传输层'));
      return;
    }
    Map<String, dynamic> snap;
    try {
      snap = await bg.snapshot();
    } catch (e) {
      // 原来这里是静默 `return`，于是「进程被杀后重开、不进对账」在日志里
      // 一条痕迹都没有，只能靠猜。对账是冷启动恢复的唯一入口，必须留证。
      unawaited(diagLog('[dl] 对账失败 $e'));
      return;
    }
    final list = (snap['nativeTasks'] as List?) ?? const [];
    unawaited(diagLog('[dl] 对账快照 ${list.length} 条、本地任务 ${_tasks.length} 个'));
    // 先把「其实早就完成」的等待者放掉，否则下载协程会一直等到用户手动暂停。
    bg.drainWaiters(list);

    final touched = <DlTask>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final nid = raw['id'];
      if (nid is! String) continue;
      final sep = nid.indexOf('|');
      if (sep <= 0) continue;
      final t = _tasks[nid.substring(0, sep)];
      if (t == null || !t.isMultiFile) continue;
      final state = '${raw['state'] ?? ''}';
      if (state == 'failed') continue;

      final idx = t.files.indexWhere((f) => f.path == nid.substring(sep + 1));
      if (idx < 0) continue;

      // 前面已完整落盘的文件算底数，再叠加原生报的这个文件已下字节。
      var base = 0;
      for (var i = 0; i < idx; i++) {
        final pf = fileOf(t.id, t.files[i].path);
        if (await pf.exists() && await pf.length() == t.files[i].size) {
          base += t.files[i].size;
        }
      }
      final got = (raw['done'] as num?)?.toInt() ?? 0;
      final fsize = t.files[idx].size;
      // 20 号问题 A：`state == 'done'` 只说明「搬过来了」，不说明「搬够了」。
      // 旧代码在这里直接取清单尺寸 `fsize`，于是一个实际只有 6% 的包在界面上
      // 变成 100%（真机 diag.log：同一秒里 `bg.update 6%` 与 `队列结束 done=15`
      // 并存）。现在一律用原生报的实际字节，并按文件尺寸封顶；原生没给 done
      // （老状态文件）才退回清单尺寸。
      final real = state == 'done'
          ? (got > 0 ? (got > fsize ? fsize : got) : fsize)
          : got;
      final cand = base + real;
      if (cand <= t.receivedBytes) continue;
      t.receivedBytes = t.totalBytes > 0 && cand > t.totalBytes
          ? t.totalBytes
          : cand;
      touched.add(t);
    }
    // 回前台补结：如果 100% 是在 isolate 被冻结期间发生的，上面的快照
    // 可能一条都对不上（nativeTasks=0），但任务其实早该完成。这里对所有
    // 任务做一次「满格 + 磁盘真值」检查，不等那 5 秒 tick —— 锁屏 13 分钟
    // 回来盯着的「校验中…」就是这么来的（K80 23:19→23:32 diag.log）。
    for (final t in _tasks.values) {
      // 安卓 L3 的 nativeTasks 快照可能为空（事件已丢 / 文件已搬走），
      // 上面按快照补不到；这里再用磁盘真值抬一次，覆盖「切后台期间字节
      // 已落盘、进度却卡在 97%」的场景。iOS 后台由方法内的守卫跳过。
      unawaited(() async {
        await _bumpProgressFromDisk(t);
        await _settleIfFull(t);
      }());
    }
    if (touched.isEmpty) return;
    for (final t in touched) {
      _emit(t);
    }
    await _persist();
  }


  /// 任务当前在磁盘上真正落了多少字节（所有已完成文件 + 每个文件的分片）。
  ///
  /// ⚠️ 不能「遇到第一个不完整文件就 break」。那条假设只在单线程顺序下载时成立；
  /// 安卓 L3 走系统 DownloadManager，三路并行会乱序完成：K80 实测 ASR 的
  /// `token_embedding.bin`（149 MB）已落盘、排在它前面的两个 `.data` 还在下，
  /// 旧实现一 break 就把这 149 MB 和两个前缀漏掉 —— 暂停时界面从 351 MB
  /// 掉到 85 MB（2026-12-12 P9）。现在每个文件独立判断，全部累加。
  Future<int> _bytesOnDisk(DlTask t) async {
    if (!t.isMultiFile) {
      final f = fileFor(t.id);
      if (await f.exists()) return await f.length();
      final p = partFor(t.id);
      return await p.exists() ? await p.length() : 0;
    }
    var acc = 0;
    for (final f in t.files) {
      final ff = fileOf(t.id, f.path);
      if (await ff.exists() && await ff.length() == f.size) {
        acc += f.size;
        continue;
      }
      final pp = partOf(t.id, f.path);
      if (await pp.exists()) acc += await pp.length();
    }
    return acc;
  }

  /// 包内每个文件都已完整落盘且内容匹配清单。
  ///
  /// `_bytesOnDisk()` 只数字节，回答不了「这 450 MB 是不是对的内容」。
  /// 100% 即时结算必须过这一关，否则原生搬来的同尺寸坏文件会被抢先判 done，
  /// 绕过 `_awaitBatchFile()` 里的 SHA 校验。
  Future<bool> _allFilesIntact(DlTask t) async {
    if (!t.isMultiFile) {
      final f = fileFor(t.id);
      return await f.exists() && t.totalBytes > 0 && await f.length() == t.totalBytes;
    }
    for (final f in t.files) {
      final ff = fileOf(t.id, f.path);
      if (!await ff.exists() || await ff.length() != f.size) return false;
      if (!await _contentMatches(ff, f)) return false;
    }
    return true;
  }

  /// 满格却没过内容校验时，用一句话说清「缺哪个文件」。
  ///
  /// 只给日志用：2026-12-14 的现场是「19 个文件搬了 18 个」，而日志里
  /// 一个字都没留，只能靠手数 `完成搬运` 的行数才找出 `vector_estimator`。
  /// 最多列 3 个，避免 19 个文件全缺时把日志撑爆。
  Future<String> _missingBrief(DlTask t) async {
    if (!t.isMultiFile) {
      final f = fileFor(t.id);
      final len = await f.exists() ? await f.length() : -1;
      return '单文件 ${t.id}（落盘 $len / 清单 ${t.totalBytes}）';
    }
    final out = <String>[];
    for (final f in t.files) {
      final ff = fileOf(t.id, f.path);
      if (!await ff.exists()) {
        out.add('${f.path}(缺)');
      } else if (await ff.length() != f.size) {
        out.add('${f.path}(${await ff.length()}/${f.size})');
      }
      if (out.length >= 3) break;
    }
    return out.isEmpty ? '字节数够但内容不符（SHA）' : out.join('、');
  }

  /// `.part` 已经和清单一样大时，验 SHA 并原子落盘，不再走网络。
  ///
  /// 这是「暂停→继续」在 K80 上的必由之路：原生 `bgPause` 拷出的 `.keep`
  /// 可能就是完整文件，`takePrefix` 搬到 `.part` 后无需再发 Range。
  /// 失败返回 false（坏分片已删），外层按 retryable 从 0 重下。
  Future<bool> _commitFullPart(
    DlTask t,
    DlFile f,
    File part,
    File finalFile,
  ) async {
    if (f.sha256.isNotEmpty && !await _shaMatches(part, f.sha256)) {
      unawaited(diagLog(
        '[dl] 续传分片已满但 SHA 不符 ${f.path}，删掉重下',
      ));
      await _tryDelete(part);
      return false;
    }
    if (await finalFile.exists()) await _tryDelete(finalFile);
    await part.rename(finalFile.path);
    return true;
  }

  /// 串行化写盘：多个 _persist 并发对同一文件 writeAsString 会互相截断，
  /// 重启后读到损坏 JSON 会整体丢弃任务列表（下载完立刻杀进程即复现）。
  Future<void> _writeChain = Future<void>.value();

  Future<void> _persist() {
    _writeChain = _writeChain.then((_) async {
      if (!await rootDir.exists()) {
        await rootDir.create(recursive: true);
      }
      final list = _tasks.values.map((t) => t.toJson()).toList();
      // 先写 .tmp 再原子改名：中途被杀也不会留下半截文件。
      final tmp = File('${_tasksFile.path}.tmp');
      await tmp.writeAsString(jsonEncode(list), flush: true);
      await tmp.rename(_tasksFile.path);
    }).catchError((Object _) {
      // 落盘失败不应打断下载流程；下一次状态变化会再写一遍。
    });
    return _writeChain;
  }

  /// 注册 / 更新任务定义（不改状态）；供 index 解析后写入。
  ///
  /// 已解析出的 `files` 不会被一次「只带 manifest 地址」的 upsert 覆盖，
  /// 否则每次启动都要重新拉一遍 manifest。
  void upsert(DlTask def) {
    final existing = _tasks[def.id];
    if (existing == null) {
      _tasks[def.id] = def;
    } else {
      // 保留运行态，仅更新 URL / 校验信息。
      _tasks[def.id] = DlTask(
        id: def.id,
        url: def.url,
        sha256: def.sha256,
        totalBytes: def.totalBytes,
        state: existing.state == DlState.done ? DlState.done : existing.state,
        receivedBytes: existing.receivedBytes,
        error: existing.error,
        files: def.files.isNotEmpty ? def.files : existing.files,
      );
    }
  }

  void _emit(DlTask t) {
    if (!_changes.isClosed) _changes.add(t.copy());
    _syncForeground();
  }

  /// 把「现在到底有没有在收字节」同步给系统。
  ///
  /// 这是**后台继续下载**的关键：没有前台服务时，App 一退到后台，进程就被降级
  /// 成 cached，Android 12+ 直接冻结（CPU 停摆、HttpClient 读不到数据），
  /// 国产 ROM 还会切断后台网络。服务跟着下载状态起停，退出即收，不留常驻通知。
  ///
  /// 注意只看 `downloading`：暂停态数据已落盘、不需要保活，用户主动暂停时
  /// 通知应该消失，而不是挂一条「已暂停」在通知栏里。
  void _syncForeground() {
    final active = <DlTask>[];
    for (final t in _tasks.values) {
      if (t.state == DlState.downloading) active.add(t);
    }
    if (active.isEmpty) {
      _fgLast = null;
      unawaited(_noticeSink.stop());
      return;
    }

    final now = DateTime.now();
    if (noticeThrottle > Duration.zero &&
        _fgLast != null &&
        now.difference(_fgLast!) < noticeThrottle) {
      return;
    }
    _fgLast = now;

    var done = 0;
    var total = 0;
    for (final t in active) {
      done += t.receivedBytes;
      total += t.totalBytes;
    }
    final text =
        noticeBuilder?.call(active.map((t) => t.id).toList(), done, total) ??
            '正在下载资源包';
    unawaited(_noticeSink.sync(text: text, done: done, total: total));
  }

  /// 一轮重试用尽 / 遇到致命错误时的统一收尾：**归位成可续传的 paused**。
  ///
  /// 这是本轮最重要的一处语义变更。旧实现把「失败」落到 [DlState.failed]，
  /// 上层再把它映射成 `PkgStatus.idle` —— 于是锁屏回来卡片**退回「下载」按钮、
  /// 进度条消失**，用户唯一看到的是「它好像从没开始过」。而字节其实好好躺在
  /// `.part` 里（截图上 ASR 从 51 MB 续到 58 MB 就是证据）。
  ///
  /// 改成 paused 之后：
  ///   * 进度条与「已下载 X MB」原地保留（`receivedBytes` 不清零）；
  ///   * 出现「继续」按钮，点一下就从断点续；
  ///   * [failedOnce] 让文案能说「网络不稳定」而不是「已暂停」；
  ///   * 仍然**不自动续**（除了网络恢复 / 回前台这两条明确的自动通道）。
  ///
  /// 为什么不是每种错误都保留字节：`sha` / `incomplete` 的坏分片已在调用方删掉，
  /// 这里只负责状态与文案，字节真值以磁盘为准。
  Future<void> _settleFailed(DlTask t, String code) async {
    // 必须先记下「是不是用户按的暂停」：下面的归位会把 pausedByUser 清成 false，
    // 自动重试的判断要用这个原值——否则用户暂停后的一次迟到失败会把包偷偷拉起。
    final wasUserPaused = t.pausedByUser;
    if (wasUserPaused) {
      // 用户已亲手按停，途中一次迟到的失败（在途请求返回 500 / io）不该把
      // 他的暂停态改写成「失败可续」——那会让 AppState 的
      // resumeInterruptedDownloads 把包自动拉起，等于违背用户停下的意愿。
      unawaited(diagLog(
        '[dl] 忽略迟到失败 ${t.id} code=$code（用户已暂停，保持暂停态）',
      ));
      return;
    }
    // 自动无限重试开启：系统失败**不进 paused 态**，保持 downloading，
    // 界面全程显示「暂停」按钮（用户随时能按停），永不闪出「继续」。
    // 失败字节保留、failedOnce 照记（文案/日志仍可知因），但状态机不交回 UI。
    if (autoRetryIndefinitely) {
      t.error = code;
      t.failedOnce = true;
      t.interrupted = false;
      unawaited(diagLog(
        '[dl] 系统失败 ${t.id} code=$code，保持下载中并自动重排（已下 ${t.receivedBytes}/${t.totalBytes}）',
      ));
      _scheduleAutoRetry(t, code);
      return;
    }
    t.state = DlState.paused;
    t.error = code;
    t.failedOnce = true;
    // 失败也属于「不是用户按的」：`interrupted` 让 UI 保留「需要点一下」的语义，
    // 与真正的用户暂停（`pausedByUser`）区分开。
    t.interrupted = true;
    t.pausedByUser = false;
    _emit(t);
    await _persist();
    unawaited(diagLog(
      '[dl] 归位 paused ${t.id} code=$code 已下 ${t.receivedBytes}/${t.totalBytes}',
    ));
  }

  /// 归位后无限自动重排下一轮（系统失败专用，用户主动暂停不走这里）。
  ///
  /// 用 [_autoRetryGen] 做代次闸：延迟等待期间若用户点了暂停 / 取消 / 重下，
  /// [_bumpAutoRetryGen] 会让这次排队自然作废，绝不把用户按停的包偷偷拉起。
  /// 重排调用 [start]——它会清掉 paused 态、重置失败标记、从 `.part` 断点续。
  void _scheduleAutoRetry(DlTask t, String code) {
    final id = t.id;
    final n = (_autoRetryCounts[id] ?? 0) + 1;
    _autoRetryCounts[id] = n;
    final gen = (_autoRetryGen[id] ?? 0) + 1;
    _autoRetryGen[id] = gen;
    final delay = autoRetryBackoff(n - 1);
    unawaited(diagLog(
      '[dl] 自动重试 $id 第 $n 次（code=$code，${delay.inSeconds}s 后重来，'
      '已下 ${t.receivedBytes}/${t.totalBytes}）',
    ));
    Future<void>.delayed(delay, () async {
      if (_disposed) return;
      // 代次变了 = 这期间用户暂停/取消/重新点过下载 → 放弃这次排队。
      if ((_autoRetryGen[id] ?? 0) != gen) return;
      final cur = _tasks[id];
      if (cur == null || cur.state == DlState.done || cur.pausedByUser) return;
      // 已经在跑（比如网络回调先一步把任务拉起）：不重复起第二轮。
      if (cur.state == DlState.downloading && _runners.containsKey(id)) return;
      await start(id);
    });
  }

  /// 作废该包所有排队中的自动重试（用户暂停 / 取消 / 清缓存 / 重下时调用）。
  void _bumpAutoRetryGen(String id) {
    _autoRetryGen[id] = (_autoRetryGen[id] ?? 0) + 1;
    _autoRetryCounts.remove(id);
  }

  /// 回前台时对账：把「界面说着正在下载、实际一个字节都不动」的僵死任务归位。
  ///
  /// 现场（23 号问题 B）：锁屏 5 分钟回来，TTS/MT 停在 51 MB，卡片仍显示
  /// 「暂停 / 取消」，像还在下。原因是停滞判定 `resp.timeout(30s)` 是 Dart 定时器，
  /// isolate 被冻结期间根本不推进；回前台 `start()` 又撞上「状态已是 downloading
  /// 且 runner 在表 → 直接 return」，僵死的连接没人接管。
  ///
  /// 做法：取一次字节快照 → 等 [window] → 零增长的强制摘掉 runner 并归位 paused。
  /// **必须真把 runner 摘掉**，否则用户点「继续」会被 `start()` 的闸门再挡一次。
  ///
  /// 三个不作为，都是为了不误伤：
  ///   * `receivedBytes == 0` 不判 —— 那是正在拉 manifest / 建连，3 秒没字节很正常；
  ///   * iOS（注入了 `NativeBgTransfer`）不判 —— 那边字节在系统进程里搬，
  ///     Dart 侧看不到增长是常态，误判会把正在后台跑的任务按停；
  ///   * 期间字节有增长就放过 —— 慢但在动，不算僵死。
  Future<int> demoteStalled({Duration window = const Duration(seconds: 3)}) async {
    if (_bg != null) return 0;
    final snapshot = <String, ({_Runner runner, int bytes})>{};
    for (final t in _tasks.values) {
      if (t.state != DlState.downloading) continue;
      final r = _runners[t.id];
      if (r == null) continue;
      if (t.receivedBytes <= 0) continue;
      snapshot[t.id] = (runner: r, bytes: t.receivedBytes);
    }
    if (snapshot.isEmpty) return 0;

    await Future<void>.delayed(window);

    var demoted = 0;
    for (final e in snapshot.entries) {
      final t = _tasks[e.key];
      if (t == null || t.state != DlState.downloading) continue;
      // 期间已被新一轮接管：那一轮有自己的 runner，别动。
      if (!identical(_runners[e.key], e.value.runner)) continue;
      if (t.receivedBytes > e.value.bytes) continue;

      e.value.runner.cancelled = true;
      // 光设标记不够：那条 `await for` 还挂在响应流上，得把它掐断，
      // 否则旧连接会继续往同一个 `.part` 写（用户点「继续」就撞文件锁）。
      e.value.runner.abort?.call();
      _runners.remove(e.key);
      t.state = DlState.paused;
      t.interrupted = true;
      t.failedOnce = false;   // 不是「试过失败」，是「连接僵死了」
      t.pausedByUser = false; // 允许网络恢复 / 回前台自动续
      t.error = 'stall';
      _emit(t);
      unawaited(_persist());
      // 用「保字节式暂停」而不是取消：僵死归位之后用户还会点继续，
      // `cancel` 会把几百 MB 一起删掉，等于惩罚了网络差的人。
      _pauseNative(t);
      unawaited(diagLog('[dl] 僵死归位 ${t.id}（${t.receivedBytes} B 零增长）'));
      demoted++;
    }
    return demoted;
  }

  /// 开始或续传下载。
  Future<void> start(String id) async {
    final t = _tasks[id];
    if (t == null) return;
    if (t.state == DlState.done) return;
    // 真的在跑：忽略重复 start。双击不该起两个 runner 抢同一个 .part。
    if (t.state == DlState.downloading && _runners.containsKey(id)) return;
    // 状态已经不是 downloading、表里却还留着 runner：那是上一轮在收尾
    // （done/failed 已广播、finally 还没摘表）。旧实现一律 return，用户看到的就是
    // 「点了下载没反应」—— 对账把包退回 idle 后紧接着点下载正好撞上这个窗口。
    // 标旧 runner 取消后接管；旧 runner 后续的 remove 用 identity 校验，不会误删。
    _runners[id]?.cancelled = true;
    // 「刚点暂停就点继续」：原生那边还在拷前缀（最大 568 MB），必须等它收尾。
    // 不等的话 enqueue 会看到 `.keep` 还没写好、当成残片删掉 —— 暂停又白按了。
    final pausing = _pausing.remove(id);
    if (pausing != null) {
      try {
        await pausing;
      } catch (_) {}
    }
    t.state = DlState.downloading;
    t.error = null;
    // 用户点过一次「继续」，「上次中断」就不该再挂着 —— 否则下到一半又断电
    // 之后，文案会一直说「上次中断」而实际上这次也在下。
    t.interrupted = false;
    // 重新开一轮：失败标记与「用户暂停」都清掉，否则这一轮再失败时
    // 会被上一次的标记污染（文案说「网络不稳定」而实际是校验失败）。
    t.failedOnce = false;
    t.pausedByUser = false;
    // 新的一轮开始：清零自动重试计数（退避从 1s 重新爬）、作废上一轮排队
    // 中的延迟重试（比如网络回调和自动重试同时把任务拉起时，只留当前这一轮）。
    _autoRetryCounts.remove(id);
    _autoRetryGen[id] = (_autoRetryGen[id] ?? 0) + 1;
    _emit(t);
    await _persist();
    // 打点：安卓 release 包原本没有任何现场证据，失败到底是「断网」还是
    // 「服务没起来」全靠猜（23 号问题 A）。这一行是取证链的起点。
    unawaited(diagLog(
      '[dl] start ${t.id} 已下 ${t.receivedBytes}/${t.totalBytes}',
    ));

    final runner = _Runner();
    _runners[id] = runner;
    final gen = (_watchGen[id] ?? 0) + 1;
    _watchGen[id] = gen;
    // 不 await：让调用方立即返回，进度经 changes 流推送。
    unawaited(_run(t, runner));
    unawaited(_watchFinalize(t, runner, gen));
  }

  /// 下载中按磁盘真值把界面进度往前抬（**只增不减**）。
  ///
  /// 专治 K80「经常卡 97%」：进度完全依赖原生 `e.done` 事件，而
  /// `vector_estimator.onnx.xz` 一个文件就占 46.6%→99.35%，它最后一条完成
  /// 事件在锁屏 / 事件拥塞时丢失后，Dart 侧进度永远停在 ~97%，尽管字节
  /// 早已落盘（暂停日志 `保留 450848695 字节` 就是整包）。三道结算保险
  /// （即时结算 / 回前台对账 / 收尾看门狗）**都要求进度 100% 才触发**，
  /// 97% 时全部短路 → 永久卡住；用户只能手动暂停→继续（走 [start] 入口
  /// 的 `doneBytes + keptBytes` 重算）才救得回来。
  ///
  /// 这里把 start 入口那一次重算变成下载中的周期对账，让卡 97% 自愈。
  /// 安全边界：
  /// - **只增不减**：真值 <= 界面进度时不动。iOS 后台下载字节在系统临时
  ///   目录、阶段磁盘是空目录，也绝不会被抹成 0（同 [restore] 的 `fromSystem`）。
  /// - **不判终态**：抬到满格后交给 [_settleIfFull]，它过 [_allFilesIntact]
  ///   内容校验，同尺寸坏文件不会被抢先判 done。
  /// - **不碰非 downloading**：暂停 / 失败态由用户与现有归位逻辑管。
  Future<void> _bumpProgressFromDisk(DlTask t) async {
    if (t.state != DlState.downloading || t.totalBytes <= 0) return;
    // iOS 后台下载：字节写进系统临时文件，阶段磁盘只有一个空目录，
    // 这里数不到真值，真实进度由原生快照（reconcileNative）补。
    if (_bg != null && t.isMultiFile && t.interrupted) return;
    final onDisk = await _bytesOnDisk(t);
    final kept = await _keptBytesOf(t);
    var truth = onDisk + kept;
    if (truth > t.totalBytes) truth = t.totalBytes;
    if (truth <= t.receivedBytes) return;
    unawaited(diagLog(
      '[dl] 磁盘真值校正 ${t.id}：${t.receivedBytes}→$truth/${t.totalBytes}',
    ));
    t.receivedBytes = truth;
    _emit(t);
    // 抬到满格：走已有结算（带内容校验），不在这里直接判 done。
    if (truth >= t.totalBytes) unawaited(_settleIfFull(t));
  }

  /// 进度已到 100% 时，按磁盘真值立刻结算。
  ///
  /// 三条路会调到这里：批量进度第一次满格、回前台对账、收尾看门狗超时。
  /// 为什么不能只等看门狗：K80 真机（23:19 diag.log）里 100% 发生在
  /// 23:19:11，当时 App 还活着；但 5 秒轮询的 isolate 随后被锁屏冻住，
  /// 直到 23:32 才第一次 tick —— 用户看到的是「校验中」卡了 13 分钟。
  /// 现在只要字节真在盘上，满格那一瞬就结算，不等任何定时器。
  ///
  /// [correctIfShort] 只在看门狗超时时打开：进度事件里原生可能「先报 done、
  /// 后搬文件」，此刻磁盘字节还没齐，直接归位会把健康下载判成失败。
  Future<void> _settleIfFull(DlTask t, {bool correctIfShort = false}) async {
    if (t.state != DlState.downloading) return;
    if (t.totalBytes <= 0 || t.receivedBytes < t.totalBytes) return;
    if (!_fullSettling.add(t.id)) return;
    try {
      final onDisk = await _bytesOnDisk(t);
      // 只比字节数会误判：原生可能把「同尺寸但内容不对」的文件搬进来，
      // 而 SHA 校验本来要等 `_awaitBatchFile()` 做。即时结算必须连内容一起验，
      // 否则坏包会被抢先判 done（原生 SHA 不符的用例当场抓到过）。
      final intact = onDisk >= t.totalBytes && await _allFilesIntact(t);
      if (intact) {
        unawaited(diagLog(
          '[dl] 100% 即时结算 ${t.id}：磁盘 $onDisk/${t.totalBytes}',
        ));
        await _completeMulti(t, t.totalBytes);
      } else {
        // **不再静默 return。** 2026-12-14 K80 · TTS 实测：19 个文件只搬到 18 个，
        // `onnx/vector_estimator.onnx.xz`（227 MB，清单 52.8%）永远留在系统下载目录。
        // 原来这里 `intact=false` 就直接跳出 try，一行日志都不打 —— 界面停在
        // 「430 MB / 430 MB 校验中」，现场只能导出 DiagLog 才看出少的是哪个文件。
        final brief = await _missingBrief(t);
        unawaited(diagLog(
          '[dl] 满格但内容不全 ${t.id}：磁盘 $onDisk/${t.totalBytes}，缺 $brief',
        ));
        if (correctIfShort) {
          // 磁盘真值没到：把进度修正回真实字节再归位，否则假的
          // receivedBytes=total 会让下一轮又停在上「100% 校验中」。
          t.receivedBytes = onDisk;
          await _settleFailed(t, 'stall');
        } else {
          // 还有自愈机会：原生可能只是「还没搬完」（ticker 兜底搬运要几秒）。
          // 主动要一次快照 —— snapshot 里对待搬的任务会重新触发 finish。
          // 限频（8 s 一次）：坏文件会一直 intact=false，不限频就是每秒一次通道往返。
          final now = DateTime.now();
          final last = _shortReconcileAt[t.id];
          if (last == null || now.difference(last) >= const Duration(seconds: 8)) {
            _shortReconcileAt[t.id] = now;
            unawaited(reconcileNative());
          }
        }
      }
    } finally {
      _fullSettling.remove(t.id);
    }
  }

  /// 收尾看门狗：字节已满却迟迟不结算时，按磁盘真值结账或归位成可续传。
  Future<void> _watchFinalize(DlTask t, _Runner runner, int gen) async {
    DateTime? fullSince;
    // 默认 5 s 一查；单测可以把 finalizeTimeout 调到毫秒级，轮询也要跟着变快。
    final tick = finalizeTimeout >= const Duration(seconds: 5)
        ? const Duration(seconds: 5)
        : Duration(
            milliseconds:
                (finalizeTimeout.inMilliseconds / 3).round().clamp(10, 1000),
          );
    // 寿命按 [watchdogLifetime] 算，**不再是写死的 60 次**（P21）：
    // 旧实现 60 × 5 s = 5 分钟就 return，而全项目只有 [start] 一处会重启它
    // —— K80 17:37:48 那轮 5.2 分钟后看门狗静默退场，界面停在 97%，
    // 后续每 tick 一次的对账（P18）也随之消失，只能靠用户暂停→继续重启；
    // 17:43:51 那轮之所以「什么都没做就好了」，是因为它启动得晚 6 分钟，
    // 对账窗口刚好覆盖到文件搬完。寿命必须比最长下载更久。
    final totalTicks = (watchdogLifetime.inMilliseconds / tick.inMilliseconds)
        .ceil()
        .clamp(1, 1000000);
    for (var i = 0; i < totalTicks; i++) {
      await Future<void>.delayed(tick);
      // 只认自己这一代 watcher：K80 diag.log 曾出现同一秒两条收尾超时，
      // 上一轮 start 的 watcher 没退干净。新 start 会递增代次，旧的自己退场。
      if (_watchGen[t.id] != gen || runner.cancelled) return;
      if (t.state != DlState.downloading || t.totalBytes <= 0) {
        fullSince = null;
        continue;
      }
      // 下载中就用磁盘真值抬进度，专治 K80「卡 97%」：进度事件丢了、
      // 字节却早已落盘时，不必等满格才动作。只增不减 + 满格走内容校验结算。
      await _bumpProgressFromDisk(t);

      // P18 进度停滞对账：`_bytesOnDisk` 只扫 App 私有目录，而安卓 L3 下载中
      // 字节还在**系统临时目录**，所以上面抬不动。MT 卡 99%（510/517 MB）就是
      // 大文件独占进度尾部（占 98.6%）时最后一条完成事件丢了，`receivedBytes`
      // 从此不涨。这里在「未满格且停滞超过 stagnantTimeout」时主动向原生要
      // 一次快照，把系统已下的字节抬上来；若系统早已 STATUS_SUCCESSFUL 但
      // 文件还没搬，reconcileNative 里的 finish 会直接触发搬运。
      // 只读 + 只增不减，慢网真没下完时不会误判终态（结算仍走满格 + 内容校验）。
      if (t.receivedBytes < t.totalBytes) {
        final now = DateTime.now();
        // P22：接近满格时用短阈值。见 [_stallLimitFor]。
        final stallLimit = _stallLimitFor(t);
        if (runner.lastSeenBytes != t.receivedBytes) {
          runner.lastSeenBytes = t.receivedBytes;
          runner.stagnantSinceMs = now.millisecondsSinceEpoch;
        } else if (runner.stagnantSinceMs > 0 &&
            now.millisecondsSinceEpoch - runner.stagnantSinceMs >=
                stallLimit.inMilliseconds) {
          // 复位计时，避免每个 tick 都打一次对账（通道调用不便宜）。
          runner.stagnantSinceMs = now.millisecondsSinceEpoch;
          if (!_stagnationReconciling) {
            _stagnationReconciling = true;
            try {
              unawaited(diagLog(
                '[dl] 进度停滞 ${t.id}：${t.receivedBytes}/${t.totalBytes} '
                '超 ${stallLimit.inMilliseconds}ms 未增长，主动对账',
              ));
              await reconcileNative();
            } finally {
              _stagnationReconciling = false;
            }
          }
        }
        fullSince = null;
        continue;
      }
      fullSince ??= DateTime.now();
      if (DateTime.now().difference(fullSince) < finalizeTimeout) continue;

      final onDisk = await _bytesOnDisk(t);
      unawaited(diagLog(
        '[dl] 收尾超时 ${t.id}：界面已 100% $fullSince 起 ${finalizeTimeout.inSeconds}s '
        '未结算，磁盘 $onDisk/${t.totalBytes}',
      ));
      runner.cancelled = true;
      await _settleIfFull(t, correctIfShort: true);
      return;
    }
  }

  /// 停滞判定该用哪个阈值（P22）：**接近满格时缩短**。
  ///
  /// 现场：K80 上 TTS / MT 都会「卡在 99%，十几秒到四十几秒后自己好了」。
  /// 根因是最后那个大文件的完成事件丢了、结算又要求进度 100%，而唯一的
  /// 主动对账要等 [stagnantTimeout]（45 s）才触发 —— 用户看到的就是这段空等。
  ///
  /// 为什么可以放心缩短：进度已经 ≥[_tailStallPercent] 时，「等一等」和
  /// 「马上对一次账」代价完全相同（对账只读原生快照、只增不减，结算仍要
  /// 过 [_allFilesIntact] 内容校验），但前者白等 40 秒。
  ///
  /// 为什么只提到 5 s 而不做「每 tick 无条件对账」：阈值与 tick 同为 5 s 时，
  /// 命中落在停住后的第一个 tick 上（实测停顿 5~10 s），已经够用，且不会在
  /// 慢网时白白多调通道。
  Duration _stallLimitFor(DlTask t) {
    if (t.totalBytes <= 0) return stagnantTimeout;
    // 整数比较，避免浮点误差：received / total >= 95%
    if (t.receivedBytes * 100 < t.totalBytes * _tailStallPercent) {
      return stagnantTimeout;
    }
    return tailStagnantTimeout;
  }

  /// [_stallLimitFor] 的百分比门限（整数，避免浮点比较）。
  static const int _tailStallPercent = 95;

  /// 下载唯一入口：先按需拉 manifest，再按单文件 / 多文件分发。
  Future<void> _run(DlTask t, _Runner runner) async {
    try {
      // 多文件包在 index 阶段只有 manifest 地址；sha256 为空即「还没解析清单」。
      // 单文件包直接带 sha256，不做 manifest 请求（兼容一期测试与直链场景）。
      if (!t.isMultiFile && t.sha256 == null) {
        if (!await _resolveManifest(t)) return;
      }
      if (t.isMultiFile) {
        await _runMulti(t, runner);
      } else {
        await _runSingle(t, runner);
      }
    } finally {
      // identity 校验：上一轮收尾时若已被新一轮接管，别把新 runner 从表里删掉。
      if (identical(_runners[t.id], runner)) _runners.remove(t.id);
    }
  }

  /// 静默刷新远端 manifest：成功则更新清单与体积，失败**不改状态**。
  ///
  /// 和 [_resolveManifest] 的区别是「失败不置 failed」——它服务于校验，
  /// 拿不到网不应该把「已下载」的包打成失败态。
  Future<bool> _refreshManifest(DlTask t) async {
    try {
      final m = await _fetcher.fetch(t.url);
      t.files = [
        for (final f in m.files)
          DlFile(path: f.path, size: f.size, sha256: f.sha256),
      ];
      t.totalBytes = m.totalBytes;
      await _persist();
      _emit(t);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 拉 manifest 并写入文件清单；totalBytes 以 manifest 为真值（修正 index 预估）。
  Future<bool> _resolveManifest(DlTask t) async {
    try {
      final m = await _fetcher.fetch(t.url);
      t.files = [
        for (final f in m.files)
          DlFile(path: f.path, size: f.size, sha256: f.sha256),
      ];
      t.totalBytes = m.totalBytes;
      await _persist();
      _emit(t);
      return true;
    } on PackageManifestException catch (e) {
      await _settleFailed(t, 'manifest_${e.code}');
      return false;
    } catch (_) {
      await _settleFailed(t, 'manifest_io');
      return false;
    }
  }

  /// 多文件包：逐文件下载 + 校验 + 原子落盘，进度按字节聚合。
  ///
  /// 两条路，**按平台分，按前后台分行不通**：
  /// - 注入了 [NativeBgTransfer]（iOS）：走 [_runMultiBatch] —— 整批文件一次
  ///   交给系统后台会话，Dart 只在事件到达时消费。锁屏 / 退后台 / 被系统回收
  ///   期间都不依赖 Dart 是否活着。
  /// - 没注入（安卓 / 桌面 / 测试）：走 [_runMultiSerial] —— 原来的 `HttpClient`
  ///   逐文件路线，**逻辑一行没改**。
  Future<void> _runMulti(DlTask t, _Runner runner) async {
    final total = t.files.fold<int>(0, (s, f) => s + f.size);
    if (total > 0) t.totalBytes = total;

    final bg = _bg;
    final completed = bg == null
        ? await _runMultiSerial(t, runner)
        : await _runMultiBatch(t, runner, bg);
    // null = 取消 / 暂停 / 失败，状态已经各自落过，不再往下判完成。
    if (completed == null) return;
    await _completeMulti(t, completed);
  }

  /// 全部文件就位后的收尾（两条路径共用）。
  Future<void> _completeMulti(DlTask t, int completed) async {
    // 看门狗与正常收尾可能同时到：结算只做一次（否则 prune / emit 会重入）。
    if (t.state == DlState.done) return;
    // 全部文件到位才算包完成。
    final complete = t.totalBytes > 0 && completed >= t.totalBytes;
    if (complete) {
      t.receivedBytes = t.totalBytes;
      // **先清旧变体残留，再宣布完成。** 同一个包 id 的档位变体共用
      // `<root>/<id>` 一个目录（[dirFor] 只按 id 分），从 int8g 换到 int4 时
      // 旧权重不属于新清单，没人认领也就没人删，两份权重会一起躺在盘里
      // （实测多占 750 MB）。
      //
      // 顺序不能反过来：`done` 一旦推给 UI，用户/上层就会认为这个包已经
      // 收拾干净，而清理还在异步路上 —— 原来就是先 `_emit(done)` 再 prune，
      // 结果「看到完成时旧权重还在」，用例 `切档位变体后清掉旧权重` 因此
      // 长期是红的（不是没删，是查得太早）。
      await _pruneStaleGraphs(t);
      t.state = DlState.done;
    } else {
      // 文件没齐但不是用户暂停：同样归位成可续传的 paused（见 [_settleFailed]）。
      // 只有 `totalBytes == 0` 这种真判不了的才留给上层当「未知」，不再落到 failed。
      t.state = DlState.paused;
      t.error = 'incomplete';
      t.failedOnce = true;
      t.interrupted = true;
      t.pausedByUser = false;
    }
    _emit(t);
    await _persist();

    if (complete) {
      // 下完立刻解压（后台 isolate），让「准备中」发生在看不见的时候，
      // 而不是用户点进翻译页才卡 5~15 秒。失败这里不处理：引擎加载模型时
      // 还会再走一次 PackageUnpacker.ensure。
      unawaited(
        PackageUnpacker.ensure(dirFor(t.id)).catchError((Object _) => 0),
      );
    }
  }

  /// 串行路线（无原生会话：安卓 / 桌面 / 测试）：逐文件下载，字节按
  /// 「前面已完成 + 当前文件 done」累加。
  ///
  /// 续传粒度到文件级：已完成的文件直接跳过，只有中断的那个文件重下剩余部分。
  ///
  /// 返回已完成的文件字节数；取消 / 暂停 / 失败时返回 null（状态已落）。
  Future<int?> _runMultiSerial(DlTask t, _Runner runner) async {
    var completed = 0;

    for (final f in t.files) {
      if (runner.cancelled) return null;
      if (runner.paused) break;

      final part = partOf(t.id, f.path);
      final finalFile = fileOf(t.id, f.path);
      await finalFile.parent.create(recursive: true);

      // 已落盘的完好文件：跳过（不重复下载）。大小相同但哈希变了（换音色、
      // 换配置）必须重下，否则「点了下载也没变化」。
      if (await finalFile.exists() &&
          await finalFile.length() == f.size &&
          await _contentMatches(finalFile, f)) {
        completed += f.size;
        t.receivedBytes = completed;
        continue;
      }

      final ok = await _downloadOneFile(
        t,
        f,
        part,
        finalFile,
        runner,
        baseBytes: completed,
      );
      if (!ok) return null;
      completed += f.size;
      t.receivedBytes = completed;
      _emit(t);
      await _persist();
    }

    if (runner.cancelled) return null;
    if (runner.paused) {
      t.state = DlState.paused;
      _emit(t);
      await _persist();
      return null;
    }
    return completed;
  }

  /// 批量路线（A+，iOS）：**扫描 → 批量投递 → 逐个等待校验**。
  ///
  /// 为什么必须批量：`URLSessionConfiguration.background` 的后台会话是系统守护
  /// 进程在跑，App 被挂起 / 回收后依然继续 —— 前提是那些任务**已经排进会话**。
  /// 旧实现把 `enqueue` 放在 for 循环里，投下一个要等 Dart 醒过来，于是「锁屏
  /// 之后一个字节都不再动」，文件永远停在切换那一刻。一次全投出去，系统就能
  /// 一口气下完，Dart 只负责事后对账。
  ///
  /// 返回已完成的文件字节数；取消 / 暂停 / 失败时返回 null（状态已落）。
  Future<int?> _runMultiBatch(
    DlTask t,
    _Runner runner,
    NativeBgTransfer bg,
  ) async {
    // ---- 阶段 1 · 扫描：只 stat，不下载 ----
    //
    // 必须**一次性扫完再投递**，不能边下边扫：
    // ① 原生 `enqueue` 见到 `dest` 已存在会直接 `skipped` 且**不发任何事件**，
    //    Dart 的 waiter 就干等 → 看门狗 30 秒后重投 → 还是 skipped → 三次判失败。
    //    所以「内容不符的旧文件」必须在投递前就删掉（换音色那种尺寸不变、
    //    内容变了的场景）。
    // ② 只有扫完才知道这一批到底要投几个文件。
    var doneBytes = 0;
    final pending = <DlFile>[];
    // 文件在 Dart `.part` 里已有的字节。**这不是可有可无的账**：上一轮
    // 「暂停 → 继续」把前缀移交给 Dart 之后，这个文件就由 Dart 的 `HttpClient`
    // 在写；此时再暂停，原生侧根本无字节可留（2026-12-12 18:14 实测
    // `[dm] 暂停 11 个、保留 0 字节`），几十 MB 全在 `.part` 里。
    // 只认 `.keep` 的话，续传会把这个文件丢回 DownloadManager（不支持 Range）
    // → 从 0 重下，界面还会从 216 MB 掉回 68 MB。
    final partBytes = <String, int>{};
    for (final f in t.files) {
      if (runner.cancelled) return null;
      if (runner.paused) break;
      final finalFile = fileOf(t.id, f.path);
      await finalFile.parent.create(recursive: true);
      if (await finalFile.exists() &&
          await finalFile.length() == f.size &&
          await _contentMatches(finalFile, f)) {
        doneBytes += f.size;
        continue;
      }
      if (await finalFile.exists()) await _tryDelete(finalFile);
      final part = partOf(t.id, f.path);
      if (await part.exists()) {
        final len = await part.length();
        if (len >= f.size) {
          // 脏数据（比清单还大）：留着只会把续传偏移算错。
          await _tryDelete(part);
        } else if (len > 0) {
          partBytes[f.path] = len;
        }
      }
      pending.add(f);
    }
    // 暂停留下的前缀（原生 `.keep`）：它算进度，但**不算** [doneBytes] ——
    // 后者是「已完整落盘」的基线，事件里的 done 还要叠加上去，重复计会虚高。
    final kept = pending.isEmpty
        ? const <String, int>{}
        : await bg.offsets();

    /// 这个文件已有多少字节可以直接算进度（`.keep` 与 `.part` 取大的那个）。
    int prefixOf(DlFile f) {
      final k = kept[NativeBgTransfer.fileId(t.id, f.path)] ?? 0;
      final p = partBytes[f.path] ?? 0;
      return k > p ? k : p;
    }

    var keptBytes = 0;
    for (final f in pending) {
      keptBytes += prefixOf(f);
    }

    // 批量投递前唯一可信的进度就是「已完整落盘的那些文件」+ 保留下来的前缀。
    //
    // **但不让进度倒退**（K80 实测暂停→继续 66.9 MB→40 MB、界面 9%→5.7%）：
    // Dart 侧 `receivedBytes` 记的是原生 DM 报的 `e.done`，它含未落盘的缓冲、
    // 是虚高的；而 `keptBytes` 是真正拷进 `.keep` 的字节（原生 copyPrefix 取
    // `min(done, 文件实际长度)`）。暂停时按虚高值显示、继续时按真值重算，
    // 一进一退界面就往回跳。这里取较大者让进度单调不减；虚高的那一截由后续
    // 真实下载自然追平（不需要重下，字节没丢，只是报数领先）。
    // 是否完成仍由 SHA + `_allFilesIntact()` 决定，钳制只影响显示，不会误判 done。
    final realBytes = doneBytes + keptBytes;
    if (realBytes > t.receivedBytes) t.receivedBytes = realBytes;
    _emit(t);

    if (runner.cancelled) return null;
    if (runner.paused) {
      t.state = DlState.paused;
      _emit(t);
      await _persist();
      return null;
    }
    if (pending.isEmpty) return doneBytes;

    // ---- 阶段 1.5 · 有前缀的文件交给 Dart 续传 ----
    //
    // 为什么不能继续用原生：**`DownloadManager` 不接受自定义 `Range` 头**
    // （2026-12-12 K80 实测：`续传投递 off=…` 打了，`*.seg` 一次都没生成，
    // 最终整文件重下、拼接分支一次没进）。Dart 的 `HttpClient` 那条路是**真续**的
    // （单文件包一直在用，有 `.part` + `bytes=N-`），把前缀交给它即可，
    // 语义与「继续」一致：只下剩下的部分。
    //
    // 两类文件都要走这里：
    //   ① 上次暂停留下了 `.keep`（原生那份前缀）→ 搬到 `.part` 再接；
    //   ② 上一轮已经是 Dart 在写，`.part` 里就有字节 → 直接接（没有 `.keep` 可搬）。
    // 只看 `.keep` 会把 ② 漏给 DownloadManager，从 0 重下。
    final resume = [
      for (final f in pending)
        if (prefixOf(f) > 0) f,
    ];
    if (resume.isNotEmpty) {
      // **只有 `.keep` 比 `.part` 长才搬**：`takePrefix` 是覆盖写，
      // 拿一小段 `.keep` 盖掉更长的 `.part` 等于白扔字节。
      final move = {
        for (final f in resume)
          if ((kept[NativeBgTransfer.fileId(t.id, f.path)] ?? 0) >
              (partBytes[f.path] ?? 0))
            NativeBgTransfer.fileId(t.id, f.path): partOf(t.id, f.path).path,
      };
      if (move.isNotEmpty) await bg.takePrefix(move);
      pending.removeWhere((f) => resume.contains(f));
      for (final f in resume) {
        if (runner.cancelled) return null;
        if (runner.paused) {
          t.state = DlState.paused;
          _emit(t);
          await _persist();
          return null;
        }
        final part = partOf(t.id, f.path);
        final finalFile = fileOf(t.id, f.path);
        await finalFile.parent.create(recursive: true);
        final ok = await _downloadOneFile(
          t,
          f,
          part,
          finalFile,
          runner,
          baseBytes: doneBytes,
        );
        if (!ok) return null;
        doneBytes += f.size;
        t.receivedBytes = doneBytes;
        _emit(t);
        await _persist();
      }
      if (pending.isEmpty) return doneBytes;
      unawaited(diagLog('[dl] 续传完成 ${resume.length} 个文件（Dart Range）'));
    }

    // ---- 阶段 2 · 批量投递：一次全给 ----
    final ctx = _BatchCtx(bg)..doneBytes = doneBytes;
    final requests = <Map<String, String>>[];
    for (final f in pending) {
      final nid = NativeBgTransfer.fileId(t.id, f.path);
      ctx.ids.add(nid);
      final off = kept[nid] ?? 0;
      if (off > 0) ctx.offs[nid] = off;
      // **必须先预约再投递**：下完的同一毫秒事件就可能回来，后订阅会漏，
      // 表现就是「文件下好了、界面永远停在 0%」。
      // `expect()` 是覆盖式写 `_waiters[id]`，所以这里预约的 Completer
      // 要自己留着交给阶段 3 —— 阶段 3 绝不能再 `expect()` 一次，
      // 那样会把「投递前就已完成」的结果丢掉，白等一个看门狗周期。
      ctx.waiters[nid] = bg.expect(nid);
      requests.add({
        'id': nid,
        'url': t.url.resolve(f.path).toString(),
        'dest': fileOf(t.id, f.path).path,
        // 清单体积：原生续传拼接后按它校验（系统的 total 在 Range 下可能只是段长）。
        'size': '${f.size}',
      });
    }

    // 一个订阅覆盖整批。进度按「已完成文件 + 各在跑文件的最新 done」聚合，
    // 所以事件乱序到达也不会跳回 0；串行那套 `baseBytes + e.done` 的写法
    // 在并发下会互相覆盖。
    final sub = bg.events.where((e) => ctx.ids.contains(e.id)).listen((e) {
      final prev = ctx.inflight[e.id] ?? 0;
      // 续传时原生只报这一段的 done，前缀要加回来（见 `_BatchCtx.offs`）。
      final done = e.done + (ctx.offs[e.id] ?? 0);
      if (done > prev) {
        ctx.inflight[e.id] = done;
        // 字节真的又动了：解除本文件的「停滞已记账」，下次再停会重新落一条。
        ctx.stallWarned.remove(e.id);
      }
      // 停滞看门狗的心跳：**只在真的有字节增长时**推进。放在事件里而不是靠
      // 轮询时间，这样「系统在报进度但很慢」不会被误判成卡死。
      ctx.lastTick[e.id] = DateTime.now();
      _applyBatchProgress(t, ctx);
      _emit(t);
    });

    try {
      await bg.enqueue(requests);
      // 投递之前系统就可能已经搬好了文件（被杀重启后由原生 handleEvents 续上）：
      // 补一刀对账，否则那些 waiter 会一直等到用户手动暂停。
      final snap = await bg.snapshot();
      bg.drainWaiters((snap['nativeTasks'] as List?) ?? const []);
    } catch (_) {
      await sub.cancel();
      await _settleFailed(t, 'bg_channel');
      return null;
    }

    // ---- 阶段 3 · 逐个等待 + 校验（顺序消费，字节早已并行推进）----
    for (final f in pending) {
      final nid = NativeBgTransfer.fileId(t.id, f.path);
      final ok = await _awaitBatchFile(t, f, runner, ctx, nid);
      if (!ok) {
        await sub.cancel();
        // 取消 / 暂停 / 失败：把整批在系统里的任务一起停掉。
        // 只停当前那一个的话，用户明明按了暂停，后台还在继续下、继续占流量。
        //
        // **但暂停时绝不能 cancel**：`cancel` 是 `manager.remove` + 删文件，
        // 刚拷出来的前缀会当场被清掉 —— 暂停又变回归零。真正停任务在
        // `_pauseNative` 里已经做完了。
        if (!runner.paused) await bg.cancel(ids: ctx.ids);
        return null;
      }
      // 这个文件已校验通过：从「在跑」挪进「已完成」，再重算总进度。
      ctx.inflight.remove(nid);
      ctx.doneBytes += f.size;
      _applyBatchProgress(t, ctx);
      _emit(t);
      await _persist();
    }

    await sub.cancel();
    return ctx.doneBytes;
  }

  /// 批量路线下的进度聚合：已完成文件 + 各在跑文件的最新 done。
  ///
  /// 可能「一下子涨得很快」（多个文件并行推进），这是真实状态，不是 bug。
  void _applyBatchProgress(DlTask t, _BatchCtx ctx) {
    final sum = ctx.inflight.values.fold<int>(0, (a, b) => a + b);
    final raw = ctx.doneBytes + sum;
    var pct = t.totalBytes > 0
        ? (raw > t.totalBytes ? t.totalBytes : raw)
        : raw;
    // 暂停→继续进度不倒退：暂停时 receivedBytes 记的是原生 DM 报的 done
    // （含未落盘缓冲、虚高），而续传重建 ctx 时各文件 inflight 从真实 .keep
    // 基线算起，raw 会小于暂停显示值 —— 界面就从 9% 掉回 5.7%（K80 实测）。
    // 字节没丢（只是报数领先），取较大者让进度单调，虚高一截由后续真实
    // 下载追平；完成判定仍走 SHA + _allFilesIntact，钳制只影响显示。
    if (pct < t.receivedBytes) pct = t.receivedBytes;
    t.receivedBytes = pct;
    // 进度第一次满格就按磁盘真值结算一次。K80 的现场是 23:19:11 已经
    // 100%、App 还活着，只是最后一条完成事件没来；等 180 秒看门狗时
    // isolate 已被锁屏冻住，用户要盯 13 分钟。ctx 里的闸保证只试一次。
    if (!ctx.fullSettleTried &&
        t.totalBytes > 0 &&
        t.receivedBytes >= t.totalBytes) {
      ctx.fullSettleTried = true;
      unawaited(_settleIfFull(t));
    }
  }

  /// 删掉上一次档位变体留在包目录里的 ONNX 图与权重。
  ///
  /// 只认 `model_int4.onnx` / `model_int8.onnx` 这两个已知族（含 `.data` /
  /// `.xz` 后缀），**不做通用清理**：清单之外的其它文件可能是将来新增的词表、
  /// 配置或解压清单（`_unpacked.json`），按「不在清单里就删」会一并误删。
  ///
  /// 失败一律吞掉 —— 这是收尾优化，删不掉最多多占点空间，不能让它把刚下完
  /// 的包判成失败。
  Future<void> _pruneStaleGraphs(DlTask t) async {
    if (!t.isMultiFile || t.files.isEmpty) return;
    final keep = {for (final f in t.files) f.path.split('/').last};
    try {
      final dir = dirFor(t.id);
      if (!await dir.exists()) return;
      await for (final e in dir.list(followLinks: false)) {
        if (e is! File) continue;
        // 文件名必须走 URI 取：`e.path` 在 Windows 上是反斜杠（`C:\…\x.onnx`），
        // 用 `split('/').last` 会拿到整条路径，正则永远不匹配 —— 表现就是
        // 「清理逻辑一行都没跑」，单测在 Windows 上一直红（iOS/安卓是 `/`，
        // 线上看不出问题，所以这个坑一直没人踩到）。
        final name = e.uri.pathSegments.isEmpty
            ? e.path
            : e.uri.pathSegments.last;
        if (keep.contains(name)) continue;
        if (!RegExp(r'^model_int[48]\.onnx(\.data|\.xz)?$').hasMatch(name)) {
          continue;
        }
        try {
          await e.delete();
          debugPrint('[dl] 清掉旧变体残留 $name（${t.id}）');
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 下载单个文件：带「断流 → 续传重试」外壳。
  ///
  /// [baseBytes] 为排在它前面、已完整落盘的文件字节数，用于聚合进度。
  ///
  /// 为什么要重试：1.1 GB 的包在弱网 / 代理下极难一次下完，而断流的典型表现
  /// 就是「进度不再增长、也不报错」（见 [stallTimeout]）。续传粒度到文件，
  /// 每次重试都从 `.part` 已有字节继续，不会让已下的几百 MB 白费。
  Future<bool> _downloadOneFile(
    DlTask t,
    DlFile f,
    File part,
    File finalFile,
    _Runner runner, {
    required int baseBytes,
  }) async {
    // P20-b：SHA 不符**不能一次就把整包停掉**。
    //
    // 现场（K80 / 6106，23 号文档第 32 章）：暂停时原生按系统报的
    // `COLUMN_BYTES_DOWNLOADED_SO_FAR` 拷前缀，这个数在这台机器上会虚高
    // （界面 90 MB、原生说保留 372 MB），于是 `.keep` 里混进了没写过的空洞。
    // 下一轮 Dart 从「前缀长度」接着续：长度必然刚好凑满清单尺寸 → 长度校验
    // 永远通过 → 只有 SHA 会失败。而旧代码把 `sha` 判成 fatal，一次就
    // `_settleFailed`，用户看到「下载已暂停：文件校验失败」，必须人工点继续。
    //
    // 现在给它**一次**自愈：作废前缀（`.part` + 原生 `.keep`/续传记账）→ 整文件
    // 从 0 重下 → 再验。只自愈一次，第二次仍不过才归位 —— 真坏的资源不该被
    // 无限重下（372 MB 一个文件，空转会烧掉整晚流量）。
    var healed = false;
    for (var attempt = 0;; attempt++) {
      final r = await _downloadOneFileOnce(
        t,
        f,
        part,
        finalFile,
        runner,
        baseBytes: baseBytes,
      );
      switch (r.outcome) {
        case _FileOutcome.ok:
          return true;
        case _FileOutcome.cancelled:
        case _FileOutcome.paused:
          return false;
        case _FileOutcome.fatal:
          if (!healed && (r.code == 'sha' || r.code == 'sha_part')) {
            healed = true;
            unawaited(diagLog(
              '[dl] 校验失败自愈 ${f.path}（code=${r.code}）：'
              '作废前缀（含原生记账）后从 0 重下',
            ));
            await _dropPrefix(t, f, part);
            continue;
          }
          // 这里以前只是 return false，状态留在 downloading、进度还在满格，
          // 用户看到的就是永久「校验中…」。任何 fatal 都必须归位成可续传。
          await _settleFailed(t, r.code);
          return false;
        case _FileOutcome.retryable:
          // 用户按了暂停 / 取消：不要把这次「可重试的失败」变成重试循环。
          if (runner.cancelled || runner.paused) return false;
          if (attempt >= maxRetries) {
            // 一轮用尽 ≠ 任务失败：归位 paused，保留字节与「继续」（见 [_settleFailed]）。
            await _settleFailed(t, r.code);
            return false;
          }
          debugPrint(
            '[download] ${f.path} 中断（${r.code}），'
            '第 ${attempt + 1}/$maxRetries 次续传重试',
          );
          await Future<void>.delayed(retryBackoff(attempt));

      }
    }
  }

  /// 把一个文件的前缀**彻底作废**：`.part` + 原生那份 `.keep` 与续传记账。
  ///
  /// 只删 `.part` 是不够的：原生 `KEY_OFF` 还在，下一轮 `bg.offsets()` 仍会把它
  /// 算成「已下 N 字节」（进度虚高），`takePrefix` 又会把同一份坏前缀搬回来 ——
  /// 于是「删了重下」变成「删了又把坏的搬回来」，SHA 永远过不去。
  ///
  /// `bg.cancel` 在原生侧正是「不要了」：删 tmp / seg / keep、清 `KEY_OFF` 与
  /// `KEY_EXPECT`。Dart 自己的 `.part` 由这里删。
  /// [part] 为 null 时只清原生那份（批量路线没有 Dart 分片）。
  Future<void> _dropPrefix(DlTask t, DlFile f, File? part) async {
    if (part != null) await _tryDelete(part);
    final bg = _bg;
    if (bg == null) return;
    try {
      await bg.cancel(ids: [NativeBgTransfer.fileId(t.id, f.path)]);
    } catch (_) {
      // 原生不在（桌面 / 测试）或通道已断：`.part` 已删，最多是原生那边
      // 留一份没人认领的 `.keep`，不影响这次重下。
    }
  }

  /// 这份 `.part` 的尾部是不是一片 0x00（**空洞**特征）。
  ///
  /// K80 上系统报的 `done` 会超前于真实写入，而部分 ROM 的临时文件是**预分配**
  /// 的：多出来的那截读出来就是 0。这种前缀一旦被当成"已下字节"接续，长度会
  /// 刚好凑满清单尺寸、内容却永远对不上 —— 只能等 SHA 失败。
  ///
  /// 只看最后 64 KB，且要求这段**全为 0** 才判空洞：真实模型里连续 64 KB 全零
  /// 几乎不会出现，误判的代价也只是这一个文件多下一次（安全方向）；漏判则由
  /// SHA 失败后的自愈兜底（见 [_downloadOneFile]）。
  Future<bool> _prefixTailIsHole(File part) async {
    const probe = 64 * 1024;
    try {
      final len = await part.length();
      if (len < probe) return false;
      final raf = await part.open();
      try {
        await raf.setPosition(len - probe);
        final tail = await raf.read(probe);
        if (tail.length < probe) return false;
        for (final b in tail) {
          if (b != 0) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// 批量路线里的「等一个文件下完并校验」（A+ 阶段 3）。
  ///
  /// 与旧 [HttpClient] 路线**语义不同**，不是简单换个实现：
  ///   * 原生只写「目标文件」，没有 `.part` —— 后台会话做不到边收边写，
  ///     所以失败就是整文件重下（要不要再试由 [maxRetries] 定）；
  ///   * SHA 校验、落盘判断仍留在 Dart：校验权不能交给原生，否则原生搬错文件
  ///     我们也发现不了；
  ///   * **进度不在这里算**：整批共用一个订阅（见 [_runMultiBatch] 阶段 2），
  ///     因为多个文件在同时跑，谁都不能用「自己看到的 done」代表整包进度。
  ///
  /// 为什么必须轮询 `runner`：用户按暂停时原生那条连接还在跑，只能主动
  /// `bgCancel(ids)` 停掉；靠 `await` 一个 Future 是等不到这个信号的。
  ///
  /// 返回 true = 这个文件已下完且校验通过。
  Future<bool> _awaitBatchFile(
    DlTask t,
    DlFile f,
    _Runner runner,
    _BatchCtx ctx,
    String nid,
  ) async {
    final bg = ctx.bg;
    final finalFile = fileOf(t.id, f.path);
    final url = t.url.resolve(f.path).toString();

    // 阶段 2 已经预约好并投递过，直接用那个 Completer。
    // **绝不能再 `expect()` 一次**：`expect()` 是覆盖式写 `_waiters[id]`，
    // 若文件在阶段 2 就已经下完（事件早到了），重新预约出来的新 Completer
    // 永远等不到第二条事件，白搭一个看门狗周期再整文件重下。
    //
    // 同理，**首轮也不能再 `enqueue` 一次**：那个任务已经排进系统会话了，
    // 重复投递会被原生按「dest 已存在」判成 skipped（或干脆并发下两遍）。
    var waiter = ctx.waiters.remove(nid);
    var pendingDelivery = waiter == null;

    // 20 号问题 C 之后这里不再需要 `continue attemptLoop` —— 后台路线的
    // 停滞不再重投，重投只发生在「系统真失败」的两个分支（普通 `continue`
    // 回到 while 顶部即可）。
    for (var attempt = 0;; attempt++) {
      if (runner.cancelled || runner.paused) {
        return _abortBatchFile(t, runner, ctx);
      }

      // 每一轮（含「阶段 2 已投递、这里只是等」的首轮）都要重置心跳基线：
      // 批量子任务在静默挂住时不会有任何事件，没有基线就永远算不出「多久没动静」，
      // 看门狗就形同不存在 —— 那正是「98% 停一整晚」的原始症状。
      ctx.lastTick[nid] = DateTime.now();

      Completer<NativeFileEvent> w;
      if (pendingDelivery) {
        // 只有阶段 2 没投过、或上一轮失败了要重投，才走到这里。
        // 重投前先把目标文件删掉：原生见 `dest` 已存在会直接 skipped
        // 且**不发任何事件**，我们就会白等一个看门狗周期。
        if (await finalFile.exists()) await _tryDelete(finalFile);
        waiter = bg.expect(nid);
        try {
          await bg.enqueue([
            {
              'id': nid,
              'url': url,
              'dest': finalFile.path,
              'size': '${f.size}',
            },
          ]);
        } catch (_) {
          await _settleFailed(t, 'bg_channel');
          return false;
        }
        pendingDelivery = false;
      }
      w = waiter!;

      NativeFileEvent? ev;
      while (ev == null) {
        ev = await Future.any<NativeFileEvent?>([
          w.future,
          Future<NativeFileEvent?>.delayed(
            const Duration(milliseconds: 500),
            () => null,
          ),
        ]);
        if (ev != null) break;
        if (runner.cancelled || runner.paused) {
          return _abortBatchFile(t, runner, ctx);
        }

        // 停滞看门狗：**iOS 独有的两条路线必须分开处理**。
        //
        // 前台 Http 路线（[stallTimeout]）靠它抓「98% 停一整晚」：那条路有
        // `.part` + Range，cancel 之后重投是接着下，真的能救回来。
        //
        // 后台会话路线（[bgStallTimeout]）**没有 Range**：cancel + 重投 = 从 0
        // 开始，30 秒一轮等于每轮扔掉已下的十几 MB，大文件永远下不完
        // （20 号问题 C）。所以这里只记一行日志，任务交给系统继续跑。
        // 真失败不会静默：`didCompleteWithError` 会以 `ev.state != done` 回来，
        // 那条分支仍然有 [maxRetries] 次整文件重下。用户可见的兜底是
        // 「暂停 → 继续」——`_abortBatchFile` + `start()` 会重建整批。
        final tick = ctx.lastTick[nid] ?? DateTime.now();
        if (DateTime.now().difference(tick) >= bgStallTimeout &&
            ctx.stallWarned.add(nid)) {
          debugPrint(
            '[download] ${f.path} 后台会话 ${bgStallTimeout.inSeconds}s 无字节，'
            '继续等（后台无 Range，不重投）',
          );
          unawaited(diagLog(
            '[dl] 后台会话 ${bgStallTimeout.inSeconds}s 无字节 ${f.path}，继续等',
          ));
        }
      }

      if (ev.state != 'done') {
        // 我们自己停的（暂停 / 取消）不该进重试，见上面分支；这里是系统侧
        // 真的失败了（断网、签名过期、搬运失败）。
        if (runner.cancelled || runner.paused) {
          return _abortBatchFile(t, runner, ctx);
        }
        final code = ev.error.isEmpty ? 'bg_${ev.state}' : ev.error;
        // 失败必须是可查的：原来只进 debugPrint，release 包里一个字都没有，
        // 「清缓存后点下载、几百毫秒就退回去」这种只能靠猜。
        //
        // 分母是 `maxRetries + 1`：`maxRetries` 是**重试**次数，首轮不算重试，
        // 所以总共会走 6 次。12-12 实测打出过「第6/5 次」——日志自相矛盾，
        // 排查时会以为重试还有富余。
        unawaited(diagLog(
          '[dl] 文件失败 ${f.path} code=$code 第${attempt + 1}/${maxRetries + 1} 次',
        ));
        _dropInflight(t, ctx, nid);
        if (attempt >= maxRetries) {
          await _settleFailed(t, code);
          return false;
        }
        debugPrint(
          '[download] ${f.path} 后台失败（$code），'
          '第 ${attempt + 1}/$maxRetries 次整文件重下',
        );
        // 同「停滞重投」：新任务从 0 报 done，进度必须退回本文件起点。
        waiter = null;
        pendingDelivery = true;   // 重投：自己预约 + 自己投递
        await Future<void>.delayed(retryBackoff(attempt));
        continue;

      }

      // 原生说「下完了」，但校验权在我们手里。
      var bad = '';
      if (!await finalFile.exists()) {
        bad = 'io';
      } else if (f.size > 0 && await finalFile.length() != f.size) {
        bad = 'size';
      } else if (f.sha256.isNotEmpty && !await _shaMatches(finalFile, f.sha256)) {
        bad = 'sha';
      }
      if (bad.isEmpty) return true;

      // 20 号 Q-1：原生报 done 却校验不过，是「假完成」唯一的现场。不落这一行，
      // 下一次复现还是只能靠推（是交付被截断，还是 cancel 与交付交叉）。
      final onDiskSize = await finalFile.exists() ? await finalFile.length() : -1;
      unawaited(diagLog(
        '[dl] 原生报 done 但校验不过 $bad（${f.path}，落盘 $onDiskSize / 清单 ${f.size}）',
      ));

      await _tryDelete(finalFile);
      _dropInflight(t, ctx, nid);
      // P20-b：坏内容可能来自原生那份 `.keep` —— `finish()` 在 `off > 0` 时会做
      // 「keep + seg」拼接，前缀是坏的，拼出来的整包就一定是坏的。重投（或把
      // 「继续」交给用户）之前必须把它作废，否则 6 次重试全打在同一份坏前缀上。
      // 批量路线没有 Dart 分片，只清原生那份。
      await _dropPrefix(t, f, null);
      if (attempt >= maxRetries) {
        // 坏文件已删、进度已由 `_dropInflight` 退回本文件起点；状态归位 paused，
        // 用户点「继续」会重下这一个文件（不是整包）。
        await _settleFailed(t, bad);
        return false;
      }
      debugPrint('[download] ${f.path} 校验不过（$bad），重下整文件');
      waiter = null;
      pendingDelivery = true;   // 重投：自己预约 + 自己投递
      await Future<void>.delayed(retryBackoff(attempt));

    }
  }

  /// 把某个在跑文件从聚合进度里摘掉，并把进度退回「它还没开始」。
  void _dropInflight(DlTask t, _BatchCtx ctx, String nid) {
    ctx.inflight.remove(nid);
    _applyBatchProgress(t, ctx);
    _emit(t);
  }

  /// 暂停 / 取消：批量路线下的统一收尾。
  ///
  /// 只回一个「本文件失败」是不够的：整批都在系统里跑，进度要退回已完成的那
  /// 一档（原生分片随临时文件一起丢），状态要落到 paused / idle。
  Future<bool> _abortBatchFile(DlTask t, _Runner runner, _BatchCtx ctx) async {
    // **只能算一次。** 这个函数是「每个在跑文件的 watcher 各自调」的：暂停时
    // 11 个文件会各调一次。第一次已经把 `inflight` 汇总进 `receivedBytes` 并清空，
    // 后面 10 次再算一遍 `doneBytes` 就等于把刚保住的字节又抹掉 ——
    // 2026-12-12 18:07 实测：`用户暂停 … 已下 147373854`，界面 1 秒后变成
    // `68 MB / 705 MB`（= 已完成小文件之和），差 79 MB。
    if (ctx.aborted) return false;
    ctx.aborted = true;

    // **取消（含清缓存）必须归零**：`cancel()` 已经把 receivedBytes 写成 0，
    // 但 runner 收尾还会跑到这里，若把 inflight 汇总写回去，就等于「取消之后
    // 进度又长回来了」——2026-12-12 实测：清缓存后点下载，日志 `已下 541837124
    // /541837124`，界面一个字节没下却显示满格。
    if (runner.cancelled) {
      ctx.inflight.clear();
      t.receivedBytes = 0;
      t.state = DlState.idle;
      t.error = null;
      t.interrupted = false;
      _emit(t);
      await _persist();
      return false;
    }
    // 暂停则相反：inflight 里是各文件真实下到的字节（已含续传前缀），
    // 这些字节紧接着会被 `_pauseNative` 拷成 `.keep` 保留下来。原来这里直接写
    // `doneBytes`，界面就从 11% 跳回 0 —— 用户说的「点暂停进度条就归零」正是这一行。
    final live = ctx.inflight.values.fold<int>(0, (a, b) => a + b);
    ctx.inflight.clear();
    final raw = ctx.doneBytes + live;
    t.receivedBytes =
        (t.totalBytes > 0 && raw > t.totalBytes) ? t.totalBytes : raw;
    t.state = runner.paused ? DlState.paused : DlState.idle;
    t.error = null;
    if (runner.cancelled) t.interrupted = false;
    _emit(t);
    await _persist();
    return false;
  }

  /// 单次尝试。
  ///
  /// 返回 [retryable] 时**不改任务状态** —— 状态留在 `downloading`，由外层
  /// 决定是再试一次还是最终判失败。这样重试期间 UI 不会闪一下「下载失败」。
  Future<({_FileOutcome outcome, String code})> _downloadOneFileOnce(
    DlTask t,
    DlFile f,
    File part,
    File finalFile,
    _Runner runner, {
    required int baseBytes,
  }) async {
    var existing = await part.exists() ? await part.length() : 0;
    if (existing > f.size) {
      await _tryDelete(part);
      existing = 0;
    }
    // P20-c：前缀尾部是一片空洞（全零）就先丢掉。
    //
    // K80 现场：原生按系统 `done` 拷前缀，`done` 超前时多出来的那截是预分配的
    // 空洞。空洞一旦进入 `.part`，后面无论接续得多正确，拼出来的整包 SHA 都过
    // 不了 —— 与其等下完 372 MB 再失败，不如现在扔掉这几百 KB。
    if (existing > 0 && await _prefixTailIsHole(part)) {
      unawaited(diagLog(
        '[dl] 前缀尾部全零（空洞）${f.path}：丢弃 $existing 字节，从 0 重下',
      ));
      await _tryDelete(part);
      existing = 0;
    }
    // K80 现场：暂停时原生把**整个文件**拷进 `.keep`，继续后前缀移交到
    // `.part`，此时 existing == f.size。旧代码照样发 `Range: bytes=size-`，
    // 服务器回 416（Range Not Satisfiable）→ fatal → 外层直接 return false，
    // 任务永远停在 downloading/100%，界面就是「校验中…」不动。
    // 分片已满就直接验 SHA 并原子落盘，别再发这个注定 416 的请求。
    if (f.size > 0 && existing == f.size) {
      final ok = await _commitFullPart(t, f, part, finalFile);
      return ok
          ? (outcome: _FileOutcome.ok, code: '')
          : (outcome: _FileOutcome.retryable, code: 'sha_part');
    }

    final url = t.url.resolve(f.path);
    late HttpClientResponse resp;
    try {
      // P21-F2：建连与「等响应头」也必须有时限。
      //
      // `connectionTimeout` 只管 DNS / TCP / TLS 握手；对端连上之后**不回响应头**
      // （CDN 边缘排队、运营商代理黑洞、Wi-Fi 掉网关但 socket 未 FIN）时，
      // `req.close()` 会永久挂住 —— 这个 try 里连 `TimeoutException` 都不会来，
      // 循环体的 `resp.timeout(stallTimeout)` 也还没机会生效，因为 `resp` 还没
      // 拿到。表现就是界面「下载中」、字节一动不动，看门狗只能干等（它只看字节）。
      // 两处都套上 [stallTimeout]，超时统一由下面既有的 `on TimeoutException`
      // 归成 `retryable('stall')` 走退避重试。
      final req = await _client.getUrl(url).timeout(stallTimeout);
      if (existing > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      resp = await req.close().timeout(stallTimeout);
      // 让 `demoteStalled` 能掐断这条在途响应：`detachSocket` + `destroy`
      // 会让 `await for` 立刻抛错，而不是干等 `stallTimeout`（最长 30 秒）。
      // 不掐的话，用户点「继续」时新旧两条流会抢同一个 `.part`（Windows 文件锁）。
      runner.abort = () {
        unawaited(() async {
          try {
            final socket = await resp.detachSocket();
            socket.destroy();
          } catch (_) {}
        }());
      };
    } on TimeoutException {
      return (outcome: _FileOutcome.retryable, code: 'stall');
    } catch (_) {
      return (outcome: _FileOutcome.retryable, code: 'io');
    }

    if (runner.cancelled) {
      await resp.drain<void>();
      return (outcome: _FileOutcome.cancelled, code: '');
    }
    if (resp.statusCode != HttpStatus.ok &&
        resp.statusCode != HttpStatus.partialContent) {
      final code = resp.statusCode;
      await resp.drain<void>();
      // 403 多见于 CDN 签名直链过期（modelscope 会 302 到带 auth_key 的
      // 地址，签名有时效），重新请求主域就能拿到新签名；5xx / 429 是服务端
      // 临时不可用。这些都值得再试一次，404 这类试一万次也一样。
      final canRetry = code == HttpStatus.forbidden ||
          code == HttpStatus.requestTimeout ||
          code == HttpStatus.tooManyRequests ||
          code >= 500;
      return (
        outcome: canRetry ? _FileOutcome.retryable : _FileOutcome.fatal,
        code: 'http_$code',
      );
    }

    // 服务端不支持 Range 却回了 200：只能从头写，并截断旧分片。
    var appendFrom = existing;
    var restart = false;
    if (existing > 0 && resp.statusCode != HttpStatus.partialContent) {
      appendFrom = 0;
      restart = true;
    }

    // P20-a：**别只信「前缀长度」这一个数。**
    //
    // 回了 206 也不代表响应体就是我们想要的那一段：中间层改写 Range、CDN 回落
    // 到整段、或者服务端按对齐边界切，都会让「前缀 + 响应体」长度刚好等于清单
    // 尺寸，长度校验永远通过，只有 SHA 会失败 —— 而 SHA 失败要重下整个文件。
    // 这里把 Content-Range 的起点/总长、以及 Content-Length 三个数核一遍：
    // 对不上就**丢掉旧分片、下一轮从 0 重新请求**（不能拿这一段当整包写）。
    if (existing > 0 && !restart && resp.statusCode == HttpStatus.partialContent) {
      final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final m = RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(cr);
      final start = m == null ? -1 : int.parse(m.group(1)!);
      final total =
          (m == null || m.group(3) == '*') ? -1 : int.parse(m.group(3)!);
      final bodyLen = resp.contentLength;
      final inRange = (start < 0 || start == existing) &&
          (total <= 0 || f.size <= 0 || total == f.size) &&
          (bodyLen <= 0 || f.size <= 0 || existing + bodyLen == f.size);
      if (!inRange) {
        await resp.drain<void>();
        runner.abort = null; // 这条响应已经结束，别再让 demoteStalled 去掐它
        await _tryDelete(part);
        unawaited(diagLog(
          '[dl] 续传范围不符 ${f.path}：请求从 $existing 起，'
          '服务端 Content-Range="$cr" body=$bodyLen 清单=${f.size}，丢弃分片从 0 重下',
        ));
        return (outcome: _FileOutcome.retryable, code: 'range');
      }
    }

    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    final partSink = part.openWrite(mode: restart ? FileMode.write : FileMode.append);
    var sinkClosed = false;
    try {
      if (appendFrom > 0) {
        await for (final chunk in part.openRead()) {
          hashInput.add(chunk);
        }
      }

      var received = appendFrom;
      // `.timeout` 是这条链路的救命索：没有它，一条被中途掐死的 TCP 连接
      // 会让 `await for` 永久挂住，进度条永远不动。
      await for (final chunk in resp.timeout(stallTimeout)) {
        if (runner.cancelled) break;
        if (runner.paused) {
          await partSink.flush();
          await partSink.close();
          sinkClosed = true;
          t.state = DlState.paused;
          // P16b：暂停这一帧也不能让进度倒退。received 从真实 .keep 基线
          // （appendFrom）起算，可能低于暂停时按 DM e.done 显示的虚高值；
          // 直接写回会造成 12%→3%（ASR 10% 暂停点 K80 实测）。取较大者。
          final pausedBytes = baseBytes + received;
          if (pausedBytes > t.receivedBytes) t.receivedBytes = pausedBytes;
          _emit(t);
          await _persist();
          return (outcome: _FileOutcome.paused, code: '');
        }
        partSink.add(chunk);
        hashInput.add(chunk);
        received += chunk.length;
        // P16b：逐 chunk 写入是 P16 第一版漏掉的那一帧 —— 继续后第一块数据
        // 到来时 baseBytes+received 会把暂停的虚高值覆盖成真实基线，界面
        // 瞬间回退。单调钳制只影响显示，完成仍走 SHA + _allFilesIntact。
        final live = baseBytes + received;
        if (live > t.receivedBytes) t.receivedBytes = live;
        _emit(t);
      }
      hashInput.close();
      await partSink.flush();
      await partSink.close();
      sinkClosed = true;

      if (runner.cancelled) {
        return (outcome: _FileOutcome.cancelled, code: '');
      }

      // 校验：单文件失败只回滚该文件，已完成的其它文件保留。
      final got = digestSink.value?.toString();
      final expect = f.sha256.toLowerCase();
      if (expect.isNotEmpty && got != expect) {
        // **赋值全部先落定，再做异步清理，最后才置状态。** 反过来的话
        // "状态已归位而 receivedBytes 还停在满格" 会有一个 await 宽度的
        // 窗口，轮询/监听正好撞进去就会被 UI 读到（就是「失败但进度条 100%」）。
        //
        // 留证：这条路线（Dart Range 续传）原来只有一句「归位 paused code=sha」，
        // 看不出是哪个文件坏了、落盘多少字节 —— 2026-12-12 DL-19 构造时，
        // 前缀被故意篡改 16 字节，日志里连文件路径都没有，只能靠百分比推。
        final onDisk = await part.exists() ? await part.length() : -1;
        unawaited(diagLog(
          '[dl] 校验不符 ${f.path}（落盘 $onDisk / 清单 ${f.size}，'
          '续传基线 $existing）',
        ));
        t.receivedBytes = baseBytes;
        await _tryDelete(part);
        // 归位统一由外层 `_downloadOneFile()` 的 fatal 分支做，避免两处
        // 同时 _settleFailed 把日志和状态写两遍。
        return (outcome: _FileOutcome.fatal, code: 'sha');
      }

      t.state = DlState.verifying;
      _emit(t);
      if (await finalFile.exists()) await finalFile.delete();
      await part.rename(finalFile.path); // 同目录 rename 原子
      t.state = DlState.downloading;
      return (outcome: _FileOutcome.ok, code: '');
    } on TimeoutException {
      // 断流：已写入的字节留在 `.part` 里，下一次请求带 Range 续上。
      return (outcome: _FileOutcome.retryable, code: 'stall');
    } catch (_) {
      return (outcome: _FileOutcome.retryable, code: 'io');
    } finally {
      // 这条响应已经结束：别再让 demoteStalled 掐一个已经不属于它的连接。
      runner.abort = null;
      if (!sinkClosed) {
        try {
          await partSink.flush();
        } catch (_) {}
        try {
          await partSink.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _runSingle(DlTask t, _Runner runner) async {
    final part = partFor(t.id);
    final finalFile = fileFor(t.id);
    try {
      var existing = await part.exists() ? await part.length() : 0;
      if (t.totalBytes > 0 && existing > t.totalBytes) {
        // 本地分片比预期大，说明脏数据，重下。
        await part.delete();
        existing = 0;
      }
      if (t.totalBytes > 0 && existing == t.totalBytes) {
        // 分片已完整，直接进校验。
        await _verifyAndCommit(t, part, finalFile);
        return;
      }

      // P21-F2：同 [_downloadOneFileOnce]，建连与等响应头都要有时限，
      // 否则对端连上却不回包时这里会永久挂住（`connectionTimeout` 管不到）。
      final req = await _client.getUrl(t.url).timeout(stallTimeout);
      if (existing > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final resp = await req.close().timeout(stallTimeout);
      if (runner.cancelled) {
        await resp.drain<void>();
        return;
      }

      var appendFrom = existing;
      var restart = false;
      if (existing > 0 && resp.statusCode != HttpStatus.partialContent) {
        // 服务端不支持 Range（返回 200 全量）：只能从头写，且必须截断旧分片。
        appendFrom = 0;
        restart = true;
      }
      if (resp.statusCode != HttpStatus.ok &&
          resp.statusCode != HttpStatus.partialContent) {
        final code = resp.statusCode;
        await resp.drain<void>();
        await _settleFailed(t, 'http_$code');
        return;
      }

      // 总字节：优先 Content-Range 的 total，其次 Content-Length + 偏移，最后任务定义。
      int total = t.totalBytes;
      final cr = resp.headers.value(HttpHeaders.contentRangeHeader);
      if (cr != null) {
        final m = RegExp(r'/(\d+)$').firstMatch(cr);
        if (m != null) total = int.parse(m.group(1)!);
      } else if (resp.contentLength > 0) {
        total = appendFrom + resp.contentLength;
      }
      if (total > 0) t.totalBytes = total;

      // 续传：把已有分片先喂进 SHA256，才能保证整包摘要正确。
      // restart 时截断（FileMode.write），否则追加（FileMode.append）。
      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      final partSink = part.openWrite(mode: restart ? FileMode.write : FileMode.append);
      var sinkClosed = false;
      try {
        if (appendFrom > 0) {
          await for (final chunk in part.openRead()) {
            hashInput.add(chunk);
          }
        }

        var received = appendFrom;
        await for (final chunk in resp.timeout(stallTimeout)) {
          if (runner.cancelled) break;
          if (runner.paused) {
            // 暂停：先把已收字节落盘，保留分片供续传。
            await partSink.flush();
            await partSink.close();
            sinkClosed = true;
            t.state = DlState.paused;
            // P16b：单文件路线同样单调钳制，避免续传首帧回退。
            if (received > t.receivedBytes) t.receivedBytes = received;
            _emit(t);
            await _persist();
            return;
          }
          partSink.add(chunk);
          hashInput.add(chunk);
          received += chunk.length;
          if (received > t.receivedBytes) t.receivedBytes = received;
          _emit(t);
        }
        hashInput.close();
        await partSink.flush();
        await partSink.close();
        sinkClosed = true;

        if (runner.cancelled) return;

        // 校验 + 原子落盘（此时分片句柄已全部释放，Windows 可安全删除）。
        t.state = DlState.verifying;
        _emit(t);
        final got = digestSink.value?.toString();
        final expect = t.sha256?.toLowerCase();
        if (expect != null && expect.isNotEmpty && got != expect) {
          t.receivedBytes = 0;
          await _tryDelete(part);
          await _settleFailed(t, 'sha');
          return;
        }

        if (await finalFile.exists()) await finalFile.delete();
        await part.rename(finalFile.path); // 同目录 rename 原子
        t.state = DlState.done;
        t.receivedBytes = t.totalBytes > 0 ? t.totalBytes : t.receivedBytes;
        _emit(t);
        await _persist();
      } finally {
        // 异常路径确保句柄释放（暂停 / 取消分支已关闭则不重复关）。
        if (!sinkClosed) {
          try {
            await partSink.flush();
          } catch (_) {}
          try {
            await partSink.close();
          } catch (_) {}
        }
      }
    } on TimeoutException {
      // 建连 / 等响应头超时：保留分片，下一次「继续」直接从断点续。
      await _settleFailed(t, 'stall');
    } catch (e) {
      await _settleFailed(t, 'io');
    }
  }

  Future<void> _verifyAndCommit(DlTask t, File part, File finalFile) async {
    t.state = DlState.verifying;
    _emit(t);
    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    await for (final chunk in part.openRead()) {
      hashInput.add(chunk);
    }
    hashInput.close();
    final got = digestSink.value?.toString();
    final expect = t.sha256?.toLowerCase();
    if (expect != null && expect.isNotEmpty && got != expect) {
      t.receivedBytes = 0;
      if (await part.exists()) await part.delete();
      await _settleFailed(t, 'sha');
      return;
    }
    if (await finalFile.exists()) await finalFile.delete();
    await part.rename(finalFile.path);
    t.state = DlState.done;
    _emit(t);
    await _persist();
  }

  void pause(String id) {
    final t = _tasks[id];
    if (t == null || t.state != DlState.downloading) return;
    _runners[id]?.paused = true;
    t.state = DlState.paused;
    // 用户主动暂停，不再算「上次中断」——文案要按他自己按的键说话。
    t.interrupted = false;
    // **这一行是 Q-3' 的全部依据**：置上之后，网络恢复 / 回前台 / 推送唤醒
    // 都不会自动把它拉起来，只有 `start()`（点「继续」）会清掉。
    t.pausedByUser = true;
    t.failedOnce = false;
    // 用户亲手按停：作废一切排队中的自动重试，绝不偷偷拉起（Q-3'）。
    _bumpAutoRetryGen(id);
    _emit(t);
    unawaited(diagLog('[dl] 用户暂停 ${t.id} 已下 ${t.receivedBytes}/${t.totalBytes}'));
    // 原生那条连接只能主动停；不停的话系统会一直下完再交付，界面却写着「已暂停」。
    // 但**不能像取消那样直接删**：`manager.remove` 会把已下字节一起删掉
    // （2026-12-12 K80 实测：暂停后 tmp 目录清空、73 MB 白下、进度归零）。
    // `_pauseNative` 先把前缀拷出来，续传才有得续。
    _pauseNative(t);
    unawaited(_persist());
  }

  void cancel(String id) {
    final t = _tasks[id];
    if (t == null) return;
    // 谁按的取消必须留证：清缓存 / 用户点取消 / 上层重试都会走到这里，
    // release 包里没有这条，就只能看着「刚点下载就被取消」发呆。
    unawaited(diagLog('[dl] cancel ${t.id} ← ${_callerHint()}'));
    _runners[id]?.cancelled = true;
    t.state = DlState.idle;
    t.receivedBytes = 0;
    t.error = null;
    t.interrupted = false;
    t.failedOnce = false;
    t.pausedByUser = false;
    // 取消是彻底不要：作废排队中的自动重试。
    _bumpAutoRetryGen(id);
    _emit(t);
    // 暂停的拷贝可能还没收尾：等它结束再取消，否则 cancel 先跑、pause 后到，
    // 会在临时目录里留下一个「取消之后才出现」的前缀，下次投递莫名其妙从中间续。
    _stopNativeAfterPause(t, () => _cancelNative(t));
    unawaited(_cleanupFiles(id));
    unawaited(_persist());
  }

  /// 删除已下载包与临时文件（保留任务定义）。
  Future<void> remove(String id) async {
    final t = _tasks[id];
    if (t == null) return;
    _runners[id]?.cancelled = true;
    final pausing = _pausing.remove(id);
    if (pausing != null) {
      try {
        await pausing;
      } catch (_) {}
    }
    _cancelNative(t);
    await _cleanupFiles(id);
    t.state = DlState.idle;
    t.receivedBytes = 0;
    t.error = null;
    t.interrupted = false;
    t.failedOnce = false;
    t.pausedByUser = false;
    _emit(t);
    await _persist();
  }

  /// 调用方线索：只取本项目里的前两帧，日志一行放得下。
  String _callerHint() {
    final lines = StackTrace.current.toString().split('\n');
    final keep = <String>[];
    for (final raw in lines) {
      final line = raw.trim();
      if (line.contains('_callerHint') || line.contains('StackTrace')) continue;
      if (line.contains('package:kunjingai_offline_translate/') ||
          line.contains('package:yileme/')) {
        keep.add(line);
        if (keep.length >= 2) break;
      }
    }
    return keep.isEmpty ? '未知' : keep.join(' ← ');
  }

  /// 原生侧的「保字节式暂停」：拷前缀 → 停系统任务。
  ///
  /// 与 [_cancelNative] 的区别只有一个，但很关键：**取消连字节一起删，暂停要留**。
  /// 拷贝在原生 io 线程做（单个文件最大 568 MB，主线程会 ANR），所以这里不等结果，
  /// 只把 Future 记进 [_pausing]，交给 `start()` 收尾。
  void _pauseNative(DlTask t) {
    final bg = _bg;
    if (bg == null || !t.isMultiFile) return;
    final ids = [
      for (final f in t.files) NativeBgTransfer.fileId(t.id, f.path),
    ];
    _pausing[t.id] = bg.pause(ids: ids);
  }

  /// 暂停的拷贝还没收尾时，把「停原生」推迟到它结束之后。
  ///
  /// 顺序反了（先 cancel 后 pause 落地）会在临时目录里留下一个「取消之后才出现」
  /// 的前缀，下次投递会莫名其妙从中间续。
  void _stopNativeAfterPause(DlTask t, void Function() stop) {
    final pausing = _pausing.remove(t.id);
    if (pausing == null) {
      stop();
      return;
    }
    unawaited(pausing.whenComplete(stop));
  }

  /// 停掉这个任务在原生侧的在途文件（非 iOS / 非多文件包为空操作）。
  void _cancelNative(DlTask t) {
    final bg = _bg;
    if (bg == null || !t.isMultiFile) return;
    unawaited(bg.cancel(ids: [
      for (final f in t.files) NativeBgTransfer.fileId(t.id, f.path),
    ]));
  }

  Future<void> _cleanupFiles(String id) async {
    // 单文件包：<id>.part / <id>.bin；多文件包：整个 <id>/ 目录。
    for (final f in [partFor(id), fileFor(id)]) {
      await _tryDelete(f);
    }
    final dir = dirFor(id);
    if (await dir.exists()) {
      for (var i = 0; i < 5; i++) {
        try {
          await dir.delete(recursive: true);
          break;
        } catch (_) {
          if (i == 4) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
    }
  }

  /// 删除文件，带少量重试（Windows 句柄释放有延迟，删除可能短暂失败）。
  Future<void> _tryDelete(File f) async {
    for (var i = 0; i < 5; i++) {
      try {
        if (await f.exists()) await f.delete();
        return;
      } catch (_) {
        if (i == 4) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  /// 关闭引擎（取消所有进行中的运行、释放客户端）。
  ///
  /// **不取消原生后台任务**：那正是 M2b 要的效果 —— 用户退到后台 / 系统回收
  /// Dart 侧对象时，450 MB 还得继续下。真要停是 [cancel] / [pause]。
  Future<void> dispose() async {
    // 作废所有排队中的自动重试：否则 dispose 后延迟回调会对已关闭的 stream
    // 调 start() → 往 closed controller 加事件抛异常。
    _disposed = true;
    for (final id in _autoRetryGen.keys) {
      _autoRetryGen[id] = _autoRetryGen[id]! + 1;
    }
    for (final r in _runners.values) {
      r.cancelled = true;
    }
    _runners.clear();
    // 等最后一次落盘完成，否则「刚下完就退出」会丢状态。
    await _writeChain;
    await _changes.close();
    _bg?.dispose();
    _client.close(force: true);
  }
}

/// 单文件下载一次的结局。
///
/// [retryable] 与 [fatal] 的区别只在「换条连接有没有可能成功」：网络抖动、
/// 断流、签名过期都可以再试；文件校验不符（sha）再试也是错的。
enum _FileOutcome { ok, cancelled, paused, retryable, fatal }

class _Runner {
  bool cancelled = false;
  bool paused = false;

  /// P18 进度停滞检测：上次观察到的进度值与时刻。
  ///
  /// 专治「MT 卡 99%（510/517 MB）」——单大文件占进度尾部时，最后一条
  /// 完成事件丢了以后，`_bytesOnDisk` 数不到系统临时目录的字节、
  /// 看门狗又只在满格才结算，整条链路没有任何一处会主动问系统「那 7 MB 下完没」。
  /// 这里记下进度最后变化的时刻，长时间不涨就主动对账一次。
  int lastSeenBytes = -1;
  int stagnantSinceMs = 0;

  /// 掐断这条在途请求（由 [ModelDownloader.demoteStalled] 用）。
  ///
  /// 为什么必须有它：`demoteStalled` 判断连接已死，但那条 `await for` 还挂在
  /// `resp.timeout(stallTimeout)` 上 —— 光设 `cancelled` 要等最长 30 秒才生效。
  /// 这期间用户点「继续」会开第二条流写同一个 `.part`，Windows 上直接文件锁
  /// 冲突，表现是「点了继续，进度卡在校验中」。`abort()` 让旧连接立刻抛错退出。
  void Function()? abort;
}

/// 批量预投递（A+）的运行时上下文：一次投递、多个文件同时推进。
///
/// 为什么不复用串行那套 `baseBytes`：串行时「前面已完成 + 当前文件 done」是
/// 唯一在跑的文件，怎么写都对；批量时**多个文件同时在收字节**，每个事件里
/// 的 `done` 只代表它自己，拿它去覆盖总进度就会互相打回 0。
class _BatchCtx {
  _BatchCtx(this.bg);

  final NativeBgTransfer bg;

  /// 本批全部文件的 nid（`<包id>|<包内路径>`）。暂停 / 取消要按它整批停。
  final List<String> ids = [];

  /// 阶段 2 预约好的 Completer，交给阶段 3 消费。
  ///
  /// **不可重复 `expect()`**：那是覆盖式写 `_waiters[id]`，二次预约会把
  /// 「投递前就已完成」的结果丢掉。
  final Map<String, Completer<NativeFileEvent>> waiters = {};

  /// 每个在跑文件的最新 done 字节（按 nid）。事件乱序到达也无所谓，取最大值。
  final Map<String, int> inflight = {};

  /// 本批是否已经收过尾（暂停 / 取消各只算一次）。
  ///
  /// 为什么需要：`_abortBatchFile` 由**每个在跑文件的 watcher 各调一次**，
  /// 而它做的第一件事就是把 `inflight` 汇总进 `receivedBytes` 再清空。
  /// 没有这个闸，第 2..N 次调用会拿空掉的 `inflight` 重算 `doneBytes`，
  /// 把刚保住的字节又抹掉（12-12 18:07：147 MB → 68 MB）。
  bool aborted = false;

  /// 续传基线：这个 nid 在暂停时留下的前缀字节数（在 `.keep` 里）。
  ///
  /// 原生报的 `done` **只算这一轮 Range 下的那段**，不含前缀；不加这一项，
  /// 「暂停 → 继续」的瞬间进度会从 73 MB 掉回 2 MB —— 用户看到的就是归零。
  final Map<String, int> offs = {};

  /// 每个文件最后一次「真的有字节增长」的时刻（停滞看门狗用）。
  ///
  /// 心跳必须来自事件而不是轮询时间：否则「系统在报进度但很慢」会被误判成卡死。
  final Map<String, DateTime> lastTick = {};

  /// 已经为哪些文件落过「无字节，继续等」的日志。
  ///
  /// 后台路线的停滞判定每 500 ms 命中一次，不设闸会把 diag.log 刷爆；
  /// 字节真恢复时由事件订阅清掉，下次停滞会再记一条。
  final Set<String> stallWarned = {};

  /// 已确认完成的文件字节数（含本次已校验通过的）。
  int doneBytes = 0;

  /// 本批是否已经试过「100% 即时结算」。进度事件会反复触发满格，
  /// 没有这个闸就每 500 ms 跑一遍 _bytesOnDisk()。
  bool fullSettleTried = false;
}

/// 收集 chunked SHA256 的 Digest。
class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
