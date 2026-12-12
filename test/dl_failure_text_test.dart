import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/features/resources/dl_failure_text.dart';

/// 下载失败的**归因**不容许含糊（12-12 真机实测的教训）。
///
/// 背景：安卓把整批文件交给系统 `DownloadManager`，失败原因是原生折出来的短码。
/// 其中两类**在开发机上永远构造不出来**：
///   * `space` —— 需要设备真的写满（K80 有 199 GB 空闲）；
///   * `dm_lost` —— 需要 ROM 把系统下载条目清掉（`pm clear com.android.providers.downloads`）。
///
/// 于是这两条只能靠单测钉住：**设备侧失败绝不许说成「网络」**。说错了用户会去
/// 开关飞行模式、换 Wi-Fi、找运营商，而真正该做的是清空间 / 重开 App。
void main() {
  /// 都是「设备 / 系统侧」的失败，一个都不该被归成网络问题。
  const deviceSide = [
    'space',
    'dm_lost',
    'dm_file',
    'dm_enqueue',
    'dm_move',
    'sha',
    'size',
    'incomplete',
    'range',
  ];

  test('设备侧错误码一律不算网络类', () {
    for (final code in deviceSide) {
      expect(
        isNetworkishFailure(code),
        isFalse,
        reason: '$code 是设备侧失败，必须说真实原因，不能引用户去查网络',
      );
    }
  });

  test('设备侧文案里不出现「网络」二字', () {
    for (final code in deviceSide) {
      final text = dlFailureText(code);
      expect(
        text.contains('网络'),
        isFalse,
        reason: '$code 的文案「$text」把设备侧失败说成了网络问题',
      );
    }
  });

  test('网络类错误码仍然算网络类', () {
    for (final code in ['io', 'stall', 'timeout', 'manifest_io', 'bg_channel']) {
      expect(isNetworkishFailure(code), isTrue, reason: '$code 应为网络类');
    }
  });

  test('关键错误码的措辞（改文案必须同步改这里）', () {
    expect(dlFailureText('space'), '存储空间不足');
    expect(dlFailureText('dm_lost'), '后台下载被系统清理');
    expect(dlFailureText('sha'), '文件校验失败');
    expect(dlFailureText('dm_enqueue'), '系统下载服务拒绝投递');
  });

  test('未知 dm_ 码有兜底，不会把裸错误码抛给用户', () {
    expect(dlFailureText('dm_xyz'), '后台下载失败');
    expect(dlFailureText('http_500'), '服务暂时不可用');
    expect(dlFailureText('something_new'), '未知错误');
  });
}
