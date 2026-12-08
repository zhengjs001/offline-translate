import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/device_tier.dart';

void main() {
  group('机型档位', () {
    test('分档边界：4500 / 6500', () {
      expect(const DeviceInfo(3999).tier, DeviceTier.low);
      expect(const DeviceInfo(4500).tier, DeviceTier.mid, reason: '4.5GB 已不属于低档');
      expect(const DeviceInfo(6499).tier, DeviceTier.mid);
      expect(const DeviceInfo(6500).tier, DeviceTier.high);
    });

    test('canUse 按门槛放行 / 拦截', () {
      expect(const DeviceInfo(4000).canUse(4500), isFalse);
      expect(const DeviceInfo(4500).canUse(4500), isTrue);
      expect(const DeviceInfo(4000).canUse(0), isTrue, reason: '无门槛的包永远可用');
    });

    test('未探测到内存时一律放行（探测失败不能锁死功能）', () {
      final state = AppState();
      expect(state.deviceRamMb, isNull);
      expect(state.canRun('asr'), isTrue);
      expect(state.startDownload('asr'), isTrue);
      expect(state.status('asr'), PkgStatus.downloading);
      state.dispose();
    });

    test('4GB 机型点下载被拦：返回 false、状态不变、给出原因', () {
      final state = AppState()
        ..configureDeviceLimits(
          ramMb: 3900, // 4GB 标称机系统上报约 3.6~3.9GB
          minRamByUiId: {'asr': 4500, 'tts': 4500},
        );

      expect(state.canRun('asr'), isFalse);
      expect(state.startDownload('asr'), isFalse);
      expect(state.lastDownloadBlock, 'ram');
      expect(state.status('asr'), PkgStatus.idle, reason: '被拦下不应进入下载态');
      expect(state.progress('asr'), 0);

      state.dispose();
    });

    test('满足门槛时正常进入下载态', () {
      final state = AppState()
        ..configureDeviceLimits(
          ramMb: 8000,
          minRamByUiId: {'asr': 4500, 'tts': 4500},
        );

      expect(state.startDownload('asr'), isTrue);
      expect(state.status('asr'), PkgStatus.downloading);
      expect(state.lastDownloadBlock, isNull);

      state.dispose();
    });

    test('没有门槛的包不受低内存影响', () {
      final state = AppState()
        ..configureDeviceLimits(ramMb: 2000, minRamByUiId: const {});

      expect(state.startDownload('asr'), isTrue);
      expect(state.status('asr'), PkgStatus.downloading);

      state.dispose();
    });

    test('已完成的包不受拦截影响（不重复下载也不报错）', () {
      final state = AppState()
        ..configureDeviceLimits(ramMb: 3900, minRamByUiId: {'asr': 4500});
      // 直接置为 done，模拟「低内存机型上已经装好的旧包」
      state.prepareReady();

      expect(state.startDownload('asr'), isTrue, reason: '已完成无需拦截');
      expect(state.status('asr'), PkgStatus.done);

      state.dispose();
    });
  });

  group('平台口径差异', () {
    // iOS 的 totalRamMb 是 ProcessInfo.physicalMemory（真实值，XS Max = 3779），
    // 安卓是 ActivityManager.totalMem（kernel 预留后）。index 里的门槛
    // 4500 / 5000 / 6000 是按安卓口径定的，iOS 必须先折算再比 —— 否则
    // 3779 全数不过，资源页会把 TTS / MT 判成「内存不足」连下载都点不了，
    // 中文播报（Kokoro）永远没机会被验证。
    test('iOS XS Max(3779) 能下载 ASR / TTS / MT：不能再被安卓口径拦下', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final state = AppState()
        ..configureDeviceLimits(
          ramMb: 3779,
          minRamByUiId: {'asr': 4500, 'tts': 5000, 'mt1': 4000},
        );

      expect(state.canRun('asr'), isTrue, reason: '4500 × 0.6 = 2700');
      expect(state.canRun('tts'), isTrue, reason: '5000 × 0.6 = 3000');
      expect(state.canRun('mt1'), isTrue, reason: '4000 × 0.6 = 2400');
      expect(state.startDownload('tts'), isTrue,
          reason: 'TTS 包必须能下，否则 Kokoro 无从验证');

      state.dispose();
    });

    test('iOS 老机（2GB）仍然要拦：折算不等于放行一切', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final state = AppState()
        ..configureDeviceLimits(ramMb: 2000, minRamByUiId: {'asr': 4500});

      expect(state.canRun('asr'), isFalse, reason: '4500 × 0.6 = 2700 > 2000');
      expect(state.startDownload('asr'), isFalse);
      expect(state.lastDownloadBlock, 'ram');

      state.dispose();
    });

    test('安卓口径不受影响：3900 仍被 4500 拦（系数为 1）', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final state = AppState()
        ..configureDeviceLimits(ramMb: 3900, minRamByUiId: {'asr': 4500});

      expect(state.canRun('asr'), isFalse);

      state.dispose();
    });
  });
}
