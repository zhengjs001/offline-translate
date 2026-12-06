import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';

/// 白噪音资源路径的回归测试。
///
/// 真实踩过一次：从 SDK 搬到宿主时把路径写成 `assets/audio/x.ogg`，而
/// audioplayers 的 `AudioCache.prefix` 默认**已经是** `assets/` —— 拼出来是
/// `assets/assets/audio/x.ogg`，bundle 里没有这个 key。`play()` 抛错后被
/// `catchError` 吞掉，界面照常显示「正在播放」，但一点声音都没有。
///
/// 所以这里不测 UI（UI 状态机是假的，真出事的是播放器），直接按 key 读文件：
/// 只要资源在 bundle 里、key 与代码里的一致，路径就没漂。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 与 noise_page.dart 的 scenes 一一对应。加场景时这里要同步加。
  const scenes = [
    'rain',
    'wave',
    'fire',
    'forest',
    'cricket',
    'cafe',
    'wind',
    'stream',
    'thunder',
    'night',
  ];

  test('10 个场景音都在 bundle 里，且按代码里的 key 能读到', () async {
    for (final s in scenes) {
      final data = await rootBundle.load('assets/audio/$s.ogg');
      expect(
        data.lengthInBytes,
        greaterThan(10 * 1024),
        reason: '$s.ogg 读不到或文件异常小（10 KB 以下基本是空文件）',
      );
    }
  });

  test('audioplayers 会自动补 assets/ 前缀 —— 传 path 时不能再带 assets/', () {
    // 这条是「代码里为什么写 audio/x.ogg 而不是 assets/audio/x.ogg」的证据。
    // 哪天 audioplayers 改了默认 prefix，这条会红，提醒同步改 `_assetOf`。
    expect(AudioCache.instance.prefix, 'assets/');
    expect('${AudioCache.instance.prefix}audio/rain.ogg', 'assets/audio/rain.ogg');
  });

  test('带 assets/ 前缀的写法确实是错的（防止有人「顺手改回去」）', () async {
    // 反面证明：这个 key 在 bundle 里读不到，正是当初没声音的原因。
    // 用 try/catch 而不是 expectLater(throwsA)：asset 读失败会在 Future 上
    // 直接报 unhandled，matcher 接不住，反而把用例本身炸掉。
    var threw = false;
    try {
      await rootBundle.load('assets/assets/audio/rain.ogg');
    } catch (_) {
      threw = true;
    }
    expect(threw, isTrue, reason: '这个 key 要是能读到，说明路径规则变了，得重新对一遍');
  });
}
