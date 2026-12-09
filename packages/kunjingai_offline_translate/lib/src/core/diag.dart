import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 往原生 `diag.log` 里写一行。iOS 实现见 `ios/Classes/DiagLog.swift`。
///
/// **为什么需要**：`debugPrint` 在 release 包里只有 `--console` 附加时才看得到，
/// 用户手上的现场永远拿不到；而 iOS 那类「内存打满被 SIGKILL」**不产生 .ips
/// 崩溃报告**（12-08 排查时翻遍 crash 目录一无所获）。唯一能留证的，就是
/// 我们自己写的这个文件 —— 所以凡是「以后可能要靠它复盘」的分支都要落一行。
///
/// [sync] 为 true 时走 `DiagLog.Fatal`（写完才返回）。用在「下一条日志可能
/// 永远写不出来」的时刻：大模型 mmap 前、可疑的强杀前。
Future<void> diagLog(String text, {bool sync = false}) async {
  try {
    await const MethodChannel('kunjingai/system')
        .invokeMethod<void>('appendDiagLog', {'text': text, 'sync': sync});
  } catch (_) {
    // 桌面 / 单测 / 安卓都注册了这个通道的其它方法但实现各异，拿不到就退回
    // 控制台。写日志失败绝不能反过来影响业务。
    debugPrint('[diag] $text');
  }
}

/// 本进程 `phys_footprint`（MB）。安卓/桌面返回 -1。
///
/// **只给诊断日志用**：通道往返约 1 ms，拿它做实时内存仲裁会拖慢主流程；
/// 真要决定「还能不能再加载一个模型」，iOS 侧有更便宜的
/// `os_proc_available_memory()`。
Future<int> diagFootprintMb() async {
  try {
    final v = await const MethodChannel('kunjingai/system')
        .invokeMethod<int>('memFootprintMb');
    return v ?? -1;
  } catch (_) {
    return -1;
  }
}
