import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/kunjingai_platform.dart';
import '../../app/tokens.dart';
import '../../core/l10n/app_strings.dart';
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
      env.add(_row('下载保活',
          running ? '在跑（宽限剩 ${remain is num ? remain.toStringAsFixed(0) : '?'} s）' : '未启动'));
      final auth = bgState['notifications'];
      env.add(_row('通知权限', '$auth',
          warn: auth == 'denied' || auth == 'notDetermined'));
    }

    // ---- 引擎 ----
    final gms = await _call(_system, 'hasGms');
    eng.add(_row('ML Kit 可用', gms == true ? '是' : (gms == false ? '否' : '探不到'),
        warn: gms != true));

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

  /// 返回结果或抛出/失败的文字；用于「值探不到」与「通道没注册」两种场景。
  Future<Object?> _call(MethodChannel ch, String method) async {
    try {
      return await ch.invokeMethod<Object?>(method);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      return 'err:${e.code}';
    } catch (e) {
      return 'exc:$e';
    }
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
                    Padding(
                      padding: const EdgeInsets.only(top: 14, bottom: 6),
                      child: Text(s.title,
                          style: TextStyle(color: p.t3, fontSize: 12, letterSpacing: 0.5)),
                    ),
                    Container(
                      decoration: BoxDecoration(
                        color: p.card,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Column(
                        children: [
                          for (var i = 0; i < s.rows.length; i++)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                              decoration: BoxDecoration(
                                border: i == s.rows.length - 1
                                    ? null
                                    : Border(bottom: BorderSide(color: p.line)),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    flex: 2,
                                    child: Text(s.rows[i].k,
                                        style: TextStyle(color: p.t2, fontSize: 12)),
                                  ),
                                  Expanded(
                                    flex: 3,
                                    child: Text(
                                      s.rows[i].v,
                                      textAlign: TextAlign.right,
                                      style: TextStyle(
                                        color: s.rows[i].warn ? p.accent : p.t1,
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
                    ),
                  ],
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

  Widget _btn(String label, VoidCallback onTap, {bool primary = false}) {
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
