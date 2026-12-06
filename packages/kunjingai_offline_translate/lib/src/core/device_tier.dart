import 'package:flutter/services.dart';

/// 机型档位（03 §7.2 / §13.5：按内存过滤包、MT 档位短路）。
enum DeviceTier { low, mid, high }

class DeviceInfo {
  final int ramMb;
  const DeviceInfo(this.ramMb);

  DeviceTier get tier {
    if (ramMb < 4500) return DeviceTier.low;   // 4GB：关 ASR / TTS
    if (ramMb < 6500) return DeviceTier.mid;   // 4~6GB：MT int8g
    return DeviceTier.high;                     // 6GB+：MT int8
  }

  /// 当前档位是否允许下载指定最低内存的包。
  bool canUse(int minDeviceRamMb) => ramMb >= minDeviceRamMb;
}

/// 设备物理内存探测（走 `kunjingai/system` 原生通道）。
///
/// `ActivityManager.MemoryInfo.totalMem` 是系统上报的物理总内存，比标称略小
/// （kernel 预留），与 index 里 4500 / 6000 的门槛同一量纲，可直接比较。
class DeviceProbe {
  static const _channel = MethodChannel('kunjingai/system');

  /// 读取总内存（MB）。探测失败返回 null —— 调用方必须按「放行」处理，
  /// 不能因为拿不到内存就把功能锁死（老 ROM / 通道异常都可能失败）。
  static Future<int?> totalRamMb() async {
    try {
      return await _channel
          .invokeMethod<int>('totalRamMb')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }
}
