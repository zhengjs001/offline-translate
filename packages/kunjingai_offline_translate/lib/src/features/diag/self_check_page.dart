import 'dart:async';
import 'dart:io' show File, Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/kunjingai_platform.dart';
import '../../app/tokens.dart';
import '../../core/app_state.dart';
import '../../core/l10n/app_strings.dart';
import '../../engine/asr/asr_service.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// iOS 自检页（隐藏入口：关于页连点版本号 7 次）。
///
/// **为什么需要这东西**：iOS 这条线的开发环境是「Windows 写代码 → GitHub
/// Actions 编译 → TestFlight 装机」，没有 Xcode、没有调试器、看不到控制台。
/// 通道有没有注册、内存吃不吃得下、模型在不在盘上，全都只能靠猜。有了
/// 这一页，装一次包就能拿到全部实测值，并且能一键复制发给开发。
///
/// 设计原则：
///   * **不依赖 SDK 的任何业务状态**（AppState 可空），这样通道没起来时也能打开；
///   * 每项都如实反映「探不到」而不是显示一个漂亮的默认值 —— 自检页撒谎比没有更糟；
///   * 结果可以整段复制，方便贴进对话。
class SelfCheckPage extends StatefulWidget {
  const SelfCheckPage({super.key});

  @override
  State<SelfCheckPage> createState() => _SelfCheckPageState();
}

class _SelfCheckPageState extends State<SelfCheckPage> {
  static const _system = MethodChannel('kunjingai/system');
  static const _bg = MethodChannel('kunjingai/bg');
  static const _mic = MethodChannel('kunjingai/mic');
  static const _melo = MethodChannel('kunjingai/melo');

  bool _running = false;
  List<_Section> _sections = const [];
  String _logTail = '';

  /// ASR 实测单独一组：它的耗时常在 10 秒以上（加载 750 MB 模型），
  /// 不能塞进 [_run] 把整个自检页卡住。
  bool _asrBusy = false;
  List<_Row> _asrRows = const [];

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() => _running = true);
    final env = <_Row>[];
    final ch = <_Row>[];
    final eng = <_Row>[];

    // ---- 环境 ----
    env.add(_row('平台', KunjingAiPlatform.name));
    env.add(_row('支持判定', KunjingAiPlatform.isSupported ? '支持' : '不支持'));
    env.add(_row('语音两屏', KunjingAiPlatform.voiceSupported ? '可用' : '未就绪'));
    if (!kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
      env.add(_row('系统', Platform.operatingSystemVersion));
    }
    final info = await _call(_system, 'deviceInfo');
    if (info is Map) {
      env.add(_row('机型', '${info['model'] ?? '-'}（${info['name'] ?? '-'}）'));
      env.add(_row('系统版本', '${info['system'] ?? '-'}'));
    }

    final ram = await _call(_system, 'totalRamMb');
    env.add(_row('物理内存', ram is int ? '$ram MB' : '探不到（${ram ?? 'null'}）',
        warn: !(ram is int && ram > 0)));

    // 本进程占用。与「物理内存」不是一回事：前者是 jetsam 的判据（XR 上约
    // 1.2~1.5 GB 就会被 SIGKILL），后者只是机器总容量。ASR 加载前后的差值
    // 才是模型真实吃的内存。
    final foot = await _call(_system, 'memFootprintMb');
    env.add(_row('进程占用', foot is int && foot > 0 ? '$foot MB' : '探不到（${foot ?? 'null'}）',
        warn: !(foot is int && foot > 0)));

    final free = await _call(_system, 'freeBytes');
    env.add(_row('可用存储',
        free is int && free > 0 ? '${(free / 1024 / 1024 / 1024).toStringAsFixed(2)} GB' : '探不到',
        warn: !(free is int && free > 0)));

    final online = await _call(_system, 'online');
    env.add(_row('网络', online == true ? '已连接' : '无连接', warn: online != true));

    final rx = await _call(_system, 'rxBytes');
    env.add(_row('累计接收', rx is int ? _mb(rx) : '探不到', warn: rx is! int));

    // ---- 通道（能否应答，直接决定功能是否可用）----
    // 每个通道挑一个**无副作用**的方法探测：
    //   system → totalRamMb、bg → takePendingRoute、mic → 无无害方法（用 stop 代打，
    //   安卓侧停止一个没跑的服务是安全的）、melo → cancel。
    ch.add(_row('kunjingai/system', await _probe(_system, 'totalRamMb')));
    ch.add(_row('kunjingai/bg', await _probe(_bg, 'takePendingRoute')));
    ch.add(_row('kunjingai/mic', await _probe(_mic, 'stop')));
    ch.add(_row('kunjingai/melo', await _probe(_melo, 'cancel')));

    // 下载保活的**实际能力**：iOS 只有几十秒宽限，安卓是前台服务。
    // 这一行是现场判断「为什么切后台就停了」的唯一依据；
    // 安卓侧没有 `bgState`（返回 err:channel-error），所以只在有值时显示。
    final bgState = await _call(_bg, 'bgState');
    if (bgState is Map) {
      final running = bgState['running'] == true;
      final remain = bgState['remaining'];
      // remain < 0 = 原生明确告知「前台，没有倒计时」。iOS 的
      // `backgroundTimeRemaining` 在前台是 DBL_MAX，原生侧已折算成 -1 才吐出来
      // （原样吐会显示 1.8e308，且 `Int()` 它会让进程 trap，见 BgBridge）。
      final remainText = remain is num && remain >= 0
          ? '宽限剩 ${remain.toStringAsFixed(0)} s'
          : '前台，无倒计时';
      env.add(_row('下载保活', running ? '在跑（$remainText）' : '未启动'));
      final auth = bgState['notifications'];
      env.add(_row('通知权限', '$auth',
          warn: auth == 'denied' || auth == 'notDetermined'));
    }

    // ---- 引擎 ----
    final gms = await _call(_system, 'hasGms');
    eng.add(_row('ML Kit 可用', gms == true ? '是' : (gms == false ? '否' : '探不到'),
        warn: gms != true));

    // sherpa-onnx 运行时版本（TTS 用）。安卓的 jar/so 是从官方 release **手拆**
    // 进仓库的、不是 Gradle 依赖，整条链路没有任何地方记录版本 —— 出怪音时
    // 第一件事就是确认到底跑在哪一版上。走 `kunjingai/melo` 的 `version`，
    // 由 VersionInfo 的 JNI 读（方法名带 `2` 后缀，见 MeloTtsBridge）。
    // 拿不到就是这一端还没接 TTS 原生层（例如 iOS），如实说探不到。
    final meloVer = await _call(_melo, 'version');
    if (meloVer is Map && meloVer['version'] is String) {
      final v = meloVer['version'] as String;
      final ort = meloVer['onnxruntime'];
      eng.add(_row(
          'sherpa-onnx',
          '${v.isEmpty ? '未知' : v}'
              '${ort is String && ort.isNotEmpty ? '（ORT $ort）' : ''}'));
      final sha = meloVer['gitSha1'];
      if (sha is String && sha.isNotEmpty) {
        eng.add(_row('sherpa 提交', _clip(sha, 10)));
      }
    } else if (meloVer is Map && meloVer['error'] != null) {
      // so 没打进包 / ABI 不匹配时 loadLibrary 会抛，原生侧已转成 error 字段，
      // 这里必须显示出来：它同时意味着 TTS 一定用不了。
      eng.add(_row('sherpa-onnx', '加载失败：${_clip('${meloVer['error']}')}', warn: true));
    } else {
      eng.add(_row('sherpa-onnx', '探不到（${meloVer ?? '通道未注册'}）'));
    }

    // ---- 日志 ----
    final log = await _call(_system, 'readDiagLog');
    _logTail = log is String ? _tail(log, 4000) : '（读不到日志：${log ?? 'null'}）';

    if (!mounted) return;
    setState(() {
      _sections = [
        _Section('环境', env),
        _Section('原生通道', ch),
        _Section('引擎', eng),
      ];
      _running = false;
    });
  }

  static _Row _row(String k, String v, {bool warn = false}) =>
      _Row(k: k, v: v, warn: warn);

  static String _mb(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

  static String _tail(String s, int n) => s.length <= n ? s : s.substring(s.length - n);

  /// 长文本截断。自检页每行是「左标签 + 右值」的两列布局，长文本会把行撑得
  /// 很高、且右对齐后首行只剩几个字，反而看不清。要全文就点「复制」。
  static String _clip(String s, [int n = 42]) {
    final one = s.replaceAll('\n', ' ');
    return one.length <= n ? one : '${one.substring(0, n)}…';
  }

  /// 返回结果或抛出/失败的文字；用于「值探不到」与「通道没注册」两种场景。
  Future<Object?> _call(MethodChannel ch, String method, [Map<String, Object?>? args]) async {
    try {
      return await ch.invokeMethod<Object?>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      return 'err:${e.code}';
    } catch (e) {
      return 'exc:$e';
    }
  }

  /// 当前进程占用（MB）；探不到返回 -1。
  Future<int> _footprint() async {
    final v = await _call(_system, 'memFootprintMb');
    return v is int ? v : -1;
  }

  /// 写一条**同步**落盘日志。iOS 上被 jetsam 杀掉时，这是唯一能留下的证据。
  Future<void> _logSync(String text) async {
    await _call(_system, 'appendDiagLog', {'text': text, 'sync': true});
  }

  /// 通道探测：区分「通道没注册」与「注册了但没这个方法」。
  ///
  /// Dart 侧这两者的异常不一样 —— 未注册是 `MissingPluginException`，
  /// 注册了但方法不存在是 `PlatformException(code=channel-error)`。
  /// 混在一起就分不清「M1 还没写」和「名字拼错了」。
  Future<String> _probe(MethodChannel ch, String method) async {
    try {
      await ch.invokeMethod<Object?>(method);
      return '已注册';
    } on MissingPluginException {
      return '未注册';
    } on PlatformException catch (e) {
      return '已注册（${e.code}）';
    } catch (e) {
      return '已注册（$e）';
    }
  }

  String _exportText() {
    final b = StringBuffer('=== 译了么 iOS 自检 ===\n');
    b.writeln('时间 ${DateTime.now().toIso8601String()}');
    for (final s in _sections) {
      b.writeln('\n【${s.title}】');
      for (final r in s.rows) {
        b.writeln('${r.k}: ${r.v}');
      }
    }
    if (_asrRows.isNotEmpty) {
      b.writeln('\n【ASR 实测】');
      for (final r in _asrRows) {
        b.writeln('${r.k}: ${r.v}');
      }
    }
    b.writeln('\n【日志尾部】\n$_logTail');
    return b.toString();
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('diag.title')),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH, vertical: 12),
                children: [
                  if (_running)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Center(
                        child: Text('检测中…', style: TextStyle(color: p.t3, fontSize: 13)),
                      ),
                    ),
                  for (final s in _sections) ...[
                    _sectionTitle(p, s.title),
                    _rowsCard(p, s.rows),
                  ],
                  // ASR 实测：单独一组。它耗时 10 秒以上，而且在这条线上
                  // **可能就是压垮进程的那一下**，所以不和其余检查挤在一起。
                  _sectionTitle(p, 'ASR 实测'),
                  if (_asrRows.isEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: p.card,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        _asrBusy
                            ? '测试中…（加载约 10 秒，界面不动是正常的）'
                            : '尚未测试。点下面按钮会真加载模型并跑一次推理。',
                        style: TextStyle(color: p.t3, fontSize: 12),
                      ),
                    )
                  else
                    _rowsCard(p, _asrRows),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: _btn(_asrBusy ? '测试中…' : '跑 ASR 实测', _asrBusy ? null : _probeAsr),
                      ),
                      // 只在 iOS 显示：安卓的 `asr` 门槛是照本平台机型定的，能装就能下；
                      // iOS 这台 XR 上报约 2.9 GB < 门槛 4500，正常路径连下载都不让开始。
                      if (!kIsWeb && Platform.isIOS) ...[
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 3,
                          child: _btn('强制下载 ASR 模型', _asrBusy ? null : _forceDownloadAsr),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(child: _btn(context.t('diag.copy'), _copy, primary: true)),
                      const SizedBox(width: 10),
                      Expanded(child: _btn(context.t('diag.rerun'), _run)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(child: _btn(context.t('diag.clearLog'), _clearLog)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (_logTail.isNotEmpty) ...[
                    Text(context.t('diag.log'),
                        style: TextStyle(color: p.t3, fontSize: 12)),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: p.panel2,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _logTail,
                        style: TextStyle(
                          color: p.t2,
                          fontSize: 10,
                          height: 1.45,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 30),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(Palette p, String title) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 6),
        child: Text(title,
            style: TextStyle(color: p.t3, fontSize: 12, letterSpacing: 0.5)),
      );

  Widget _rowsCard(Palette p, List<_Row> rows) {
    return Container(
      decoration: BoxDecoration(
        color: p.card,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                border: i == rows.length - 1
                    ? null
                    : Border(bottom: BorderSide(color: p.line)),
              ),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(rows[i].k, style: TextStyle(color: p.t2, fontSize: 12)),
                  ),
                  Expanded(
                    flex: 3,
                    child: Text(
                      rows[i].v,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        color: rows[i].warn ? p.accent : p.t1,
                        fontSize: 12,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _btn(String label, VoidCallback? onTap, {bool primary = false}) {
    final p = Tokens.of(context);
    return GestureDetector(
      onTap: _running ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 13),
        decoration: BoxDecoration(
          color: primary ? p.accent : Colors.transparent,
          border: Border.all(color: primary ? Colors.transparent : p.line2),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Center(
          child: Text(
            label,
            style: TextStyle(
              color: primary ? Colors.white : p.t1,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _exportText()));
    if (!mounted) return;
    showProtoToast(context, context.t('diag.copied'));
  }

  Future<void> _clearLog() async {
    await _call(_system, 'clearDiagLog');
    if (!mounted) return;
    setState(() => _logTail = '');
    showProtoToast(context, context.t('diag.logCleared'));
  }

  /// ASR 实测：模型在不在 → 加载耗时与内存增额 → 推理 RTF 与内存峰值。
  ///
  /// **为什么每段开始前都要写一条同步日志**：iOS 上这条链路最可能的失败形态
  /// 不是抛异常，而是加载到一半被 jetsam **SIGKILL** —— 没有异常、没有
  /// `didReceiveMemoryWarning`、TestFlight 也看不到崩溃（它不是 crash）。
  /// 那种情况下页面上什么都留不下，只有崩溃前落盘的那一行能说明死在哪一段。
  /// 所以这里用 [_logSync] 而不是普通日志。
  Future<void> _probeAsr() async {
    if (_asrBusy) return;
    setState(() {
      _asrBusy = true;
      _asrRows = const [];
    });

    final rows = <_Row>[];
    void flush() {
      if (mounted) setState(() => _asrRows = List.of(rows));
    }

    final asr = AsrService.instance;
    try {
      // ---- 1. 模型在盘？----
      // 这一项先查：iOS 的资源包走 M2b 的后台会话下载，是最新打通的链路，
      // 「一个字都没下下来」比「下下来跑不动」更常见。
      final dir = await asr.resolveModelDir();
      if (dir == null) {
        rows.add(_row('模型', '不在盘上（${asr.issue}）', warn: true));
        flush();
        await _logSync('ASR 实测中止：模型不在盘（${asr.issue}）');
        return;
      }
      var bytes = 0;
      var enc = '?';
      await for (final e in dir.list(followLinks: false)) {
        if (e is! File) continue;
        bytes += await e.length();
        if (e.path.endsWith(AsrService.dynEncoderFile)) enc = 'dyn';
        if (e.path.endsWith(AsrService.fixedEncoderFile)) enc = 'fixed';
      }
      rows.add(_row('模型', '${(bytes / 1048576).toStringAsFixed(0)} MB · encoder=$enc'));
      flush();

      // ---- 2. 加载 ----
      if (asr.ready) {
        rows.add(_row('加载', '已在内存（前次会话加载过）'));
        flush();
      } else {
        final before = await _footprint();
        await _logSync('ASR 加载开始 footprint=${before}MB');
        // 逐阶段记耗时：真机上这一步 5~6 秒，只看总时长无法判断该优化谁
        // （184 MB 的 encoder？149 MB 的 embedding？还是扫盘挑包？）。
        final stages = <String, int>{};
        final sw = Stopwatch()..start();
        await asr.warmUp(trace: (stage, ms) => stages[stage] = ms);
        sw.stop();
        final after = await _footprint();
        await _logSync('ASR 加载完成 ${sw.elapsedMilliseconds}ms footprint=${after}MB');
        if (stages.isNotEmpty) {
          final detail = stages.entries.map((e) => '${e.key}=${e.value}ms').join(' ');
          await _logSync('ASR 加载分解 $detail');
          rows.add(_row('加载分解', detail));
        }
        rows.add(_row(
          '加载',
          asr.ready
              ? '${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)} s · 内存 +${after - before} MB'
              : '失败（${asr.issue}）',
          warn: !asr.ready,
        ));
        flush();
        if (!asr.ready) return;
      }

      // ---- 3. 推理 + 峰值采样 ----
      // 峰值只能在**跑的时候**采：ORT 的内存池、KV 缓存都在 run 期间涨，
      // 结束后不一定立刻回落。所以边跑边抽，同时记录结束后的值 —— 两者差距大
      // 说明有没释放的原生张量（`present_*` 就是要手动 dispose 的那批）。
      var peak = await _footprint();
      final ticker = Timer.periodic(const Duration(milliseconds: 200), (_) async {
        final m = await _footprint();
        if (m > peak) peak = m;
      });

      const secs = 3;
      final pcm = _probePcm(seconds: secs);
      final sw = Stopwatch()..start();
      final r = await asr.engine.transcribe(pcm, maxTokens: 24);
      sw.stop();
      ticker.cancel();
      final after = await _footprint();

      final rtf = sw.elapsedMilliseconds / (secs * 1000);
      rows.add(_row(
        '推理',
        '${secs}s 音频 → ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)} s'
            ' · RTF ${rtf.toStringAsFixed(2)}',
        // RTF≥1 表示识别比说话还慢，实时同传根本追不上；0.6 起就该警惕。
        warn: rtf > 0.6,
      ));
      rows.add(_row(
        '内存峰值',
        '$peak MB（结束后 $after MB）',
        // XR 是 3 GB 机型，单进程额度约 1.2~1.5 GB，超了直接 SIGKILL。
        warn: peak > 1200,
      ));
      rows.add(_row('识别输出', r.text.isEmpty ? '（空）' : _clip(r.text)));
      await _logSync(
        'ASR 实测 peak=${peak}MB rtf=${rtf.toStringAsFixed(2)} tail=${after}MB tokens=${r.tokens}',
      );
    } catch (e) {
      // 例如 ORT 建会话失败（图与权重不匹配）、内存不足抛错 —— 这些是**能捕获**的
      // 那一类，能拿到文字就说明还有救。
      rows.add(_row('异常', '$e', warn: true));
      await _logSync('ASR 实测异常: $e');
    } finally {
      flush();
      if (mounted) setState(() => _asrBusy = false);
    }
  }

  /// 绕过机型档位强制下载 ASR 模型（这个按钮只在 iOS 显示）。
  ///
  /// iPhone XR 上报约 2.9 GB，而 `asr` 包在 index 里写的是 `minDeviceRamMb: 4500`，
  /// 正常路径会被 `startDownload` 里的 `canRun` 判成 `ram` 拦下 —— 资源页连下载
  /// 都点不了，自检页也就只能显示「模型不在盘上」。
  ///
  /// 但 F2 要回答的恰恰是「XR 上跑 ASR 会不会被 jetsam 杀掉」，必须真跑一次才有
  /// 结论。「不能试」和「试过不行」是两件事，前者没有信息量。
  ///
  /// 只突破**下载**门槛；加载阶段该 OOM 还是 OOM —— 那本身就是我们要的结论，
  /// 而且 `_probeAsr` 在加载前用同步日志打过点，被杀后重启能看出死在哪一段。
  Future<void> _forceDownloadAsr() async {
    final st = KunjingAiRuntime.state;
    if (st == null) {
      if (mounted) showProtoToast(context, '运行时还没起来，稍后重试');
      return;
    }
    final ok = st.startDownload('asr', force: true);
    if (!mounted) return;
    showProtoToast(
      context,
      ok
          ? '已开始下载（约 909 MB）。回资源页看进度，下完再回来测'
          : '没能开始：${st.lastDownloadBlock ?? '未知原因'}',
    );
  }

  /// 探针音频：低幅双音（约 -34 dBFS），与引擎自带预热信号同款。
  ///
  /// 不能用全零：mel 会对 `log(0)` 出 -inf，而且全静音会被裁成极少帧，等于只测了
  /// 个空壳。低幅正弦够被当成「有声」，帧数也够 encoder 真跑一遍。
  ///
  /// 注意它测的是**性能**（RTF / 内存），不是识别准确率 —— 双音当然识别不出词。
  static Float32List _probePcm({int seconds = 3}) {
    const rate = 16000;
    final n = rate * seconds;
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / rate;
      pcm[i] = 0.02 * math.sin(2 * math.pi * 440 * t) +
          0.01 * math.sin(2 * math.pi * 1200 * t);
    }
    return pcm;
  }
}

class _Row {
  const _Row({required this.k, required this.v, this.warn = false});
  final String k;
  final String v;
  final bool warn;
}

class _Section {
  const _Section(this.title, this.rows);
  final String title;
  final List<_Row> rows;
}
