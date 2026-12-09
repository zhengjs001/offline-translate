import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 机型档位（03 §7.2 / §13.5：按内存过滤包、MT 档位短路）。
enum DeviceTier { low, mid, high }

class DeviceInfo {
  final int ramMb;
  const DeviceInfo(this.ramMb);

  DeviceTier get tier {
    if (ramMb < 4500) return DeviceTier.low;   // 4GB：关 ASR / TTS
    if (ramMb < 6500) return DeviceTier.mid;   // 4~6GB：MT int8g（<4.1GB 走 int4）
    return DeviceTier.high;                     // 6GB+：MT int8
  }

  /// iOS 上把 index 门槛折算成 iOS 口径的系数。
  ///
  /// 两平台的 `totalRamMb` 不是同一量纲：
  /// - Android：`ActivityManager.MemoryInfo.totalMem`，kernel 预留后比标称小
  ///   300~500 MB（4GB 机 ≈ 3.6~3.9 GB、6GB 机 ≈ 5.5~5.8 GB）。资源 index 里
  ///   的 4500 / 5000 / 6000 门槛就是按这个口径定的。
  /// - iOS：`ProcessInfo.physicalMemory`，是**真实物理内存**（iPhone XS Max =
  ///   3779 MB），且没有安卓那套 GMS / 厂商皮肤常驻，同样物理内存的可用余量
  ///   明显更大。
  ///
  /// 不折算的后果（实测踩到）：3779 去比 4500 / 5000 / 6000 全部不过，资源页把
  /// TTS 与 MT 判成「设备内存不足，无法运行该资源包」，**点下载直接拦下** ——
  /// 而这台机上 ASR 明明跑得好好的（常驻 1.05 GB）。更糟的是 TTS 包下不下来，
  /// 中文播报就永远没机会被验证。
  ///
  /// 系数沿用 Kokoro / Supertonic 已经确立的口径（iOS 门槛 3000 对应安卓
  /// 5000，见两个引擎的 `minRamMb`），即 0.6。
  static double get _thresholdScale =>
      defaultTargetPlatform == TargetPlatform.iOS ? 0.6 : 1.0;

  /// 当前档位是否允许下载指定最低内存的包。
  ///
  /// [minDeviceRamMb] 传的是 index 里的原始值（安卓口径），换算在这里统一做，
  /// 避免每个调用点各写一份平台判断。
  bool canUse(int minDeviceRamMb) =>
      ramMb >= minDeviceRamMb * _thresholdScale;

  /// index 门槛折算成本机口径的 MB 值（UI 显示「需 N GB」用同一个数）。
  int effectiveMinRamMb(int minDeviceRamMb) =>
      (minDeviceRamMb * _thresholdScale).round();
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
