import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 机型档位（03 §7.2 / §13.5：按内存过滤包、MT 档位短路）。
enum DeviceTier { low, mid, high }

/// 安卓神经 TTS 的整机内存门槛（MB，kernel 预留后的口径）。
///
/// 真源是 index 里 `tts.all.minDeviceRamMb = 5000`，这个常量只是给
/// [resolveTtsRoute] 用的同步副本 —— 那个函数在 build 期被调用，不能 await
/// 读 index。两边改动必须同步：index 调门槛而这里没调，界面就会放行到一台
/// 注定播放失败的机器上。
const int kNeuroTtsMinRamMb = 5000;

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

  /// 上次读到的整机内存（MB）。同一次进程里物理内存不会变，读一次就够。
  ///
  /// 为什么放在这里而不是各调用点自己缓存：`resolveTtsRoute` 是**同步**函数
  /// （build 期要判喇叭灰不灰），没法 await 通道；它只能读这个缓存。启动时
  /// 资源页 / `configureDeviceLimits` 都会走一次 [totalRamMb]，缓存自然就有了。
  static int? _cachedRamMb;
  static int? get cachedTotalRamMb => _cachedRamMb;

  @visibleForTesting
  static void debugSetCachedRamMb(int? mb) => _cachedRamMb = mb;

  /// 读取总内存（MB）。探测失败返回 null —— 调用方必须按「放行」处理，
  /// 不能因为拿不到内存就把功能锁死（老 ROM / 通道异常都可能失败）。
  static Future<int?> totalRamMb() async {
    try {
      final v = await _channel
          .invokeMethod<int>('totalRamMb')
          .timeout(const Duration(seconds: 2));
      if (v != null && v > 0) _cachedRamMb = v;
      return v;
    } catch (_) {
      return null;
    }
  }

  /// 安卓整机可用内存与 LMK 阈值（MB）。**只用于「还剩多少」型判定**。
  ///
  /// 为什么不用 `Debug.MemoryInfo.totalPss` 代替 iOS 的 `phys_footprint`：
  /// - PSS 是本进程**已触碰**的内存，mmap 进来但没落页的模型文件不计；
  /// - iOS 的闸门问「我用了多少」，安卓真正会杀你的是 kernel 的 LMK，
  ///   它看的是整机剩余与 `threshold` 的关系 —— 判据必须跟杀人机制一致。
  ///
  /// 读不到（非安卓 / 老 ROM / 通道异常）返回 null，调用方按「放行」处理。
  static Future<({int availMb, int thresholdMb})?> androidMemInfo() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      final m = await _channel.invokeMapMethod<String, dynamic>('memInfo')
          .timeout(const Duration(seconds: 2));
      final avail = m?['availMb'];
      final thr = m?['thresholdMb'];
      if (avail is! int || thr is! int) return null;
      return (availMb: avail, thresholdMb: thr);
    } catch (_) {
      return null;
    }
  }
}
