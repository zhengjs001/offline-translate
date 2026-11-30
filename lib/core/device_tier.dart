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
