/// 下载失败的**归因**与**文案**（纯函数，无 BuildContext）。
///
/// 为什么单独拎出来：这两张表原来埋在 `_ResourcesPageState` 的私有静态方法里，
/// 只有真机撞到对应错误码才验得到 —— 而「存储满」「系统把下载任务清了」这两类
/// 在开发机上永远构造不出来。归因错了的代价很实在：12-12 实测设备侧失败若被
/// 说成「网络不稳定」，用户会去开关飞行模式、换 Wi-Fi，白折腾一趟。
///
/// 现在它们可以在单测里逐个错误码断言（`test/dl_failure_text_test.dart`）。
library;

/// 这个错误码算不算「网络类」。
///
/// 只有网络类的归位才允许出现「网络不稳定」这类措辞，其余（写盘、投递被系统拒、
/// 校验失败）必须说清真实原因。
///
/// `dm_enqueue` / `dm_*` 是系统下载器拒绝或搬运失败，**不是**网络；
/// `dm_lost` 是系统里的任务被 ROM 清了，也不是网络。
bool isNetworkishFailure(String code) =>
    code == 'io' ||
    code == 'stall' ||
    code == 'timeout' ||
    code == 'manifest_io' ||
    code == 'bg_channel';

/// 错误码 → 用户看得懂的一句话。
///
/// 安卓 `DownloadManager` 的失败原因会被原生折成 `space` / `dm_*` 这类短码
/// （见 `DownloadManagerBridge` 的 `reason`），这里只负责翻译，不再改写归因。
String dlFailureText(String code) => switch (code) {
      'io' || 'manifest_io' || 'stall' || 'timeout' => '网络连接中断',
      'sha' => '文件校验失败',
      'incomplete' || 'size' => '文件不完整',
      'range' => '续传失败',
      'bg_channel' => '后台下载服务不可用',
      'space' => '存储空间不足',
      'dm_file' => '文件写入失败',
      'dm_lost' => '后台下载被系统清理',
      'dm_enqueue' => '系统下载服务拒绝投递',
      'dm_move' => '文件落盘失败',
      'http_404' || 'manifest_http_404' => '资源不存在',
      'http_403' || 'manifest_http_403' => '无权访问资源',
      _ => code.startsWith('http_') || code.startsWith('manifest_')
          ? '服务暂时不可用'
          : code.startsWith('dm_')
              ? '后台下载失败'
              : '未知错误',
    };
