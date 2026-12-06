/// 商店宣传图专用的**演示态开关**。
///
/// 目的：同声听译 / 面对面这两个页面在真机上需要「蓝牙外设已连接 + ASR/TTS 包已下载」
/// 才进得去，而且进去后是空列表——直接截屏只能得到一句「暂无内容」，没法当商店图。
/// 这里放一个编译期开关，把门控放行、给对话列表塞入示例句，用**真实 UI**渲染后截屏。
///
/// 安全边界：必须显式 `--dart-define=PROMO_SHOTS=true` 才为 true
/// （`bool.fromEnvironment` 只认 `true`，写 `1` 会得到 false）。
///
/// 默认构建（`flutter build apk --release` / `appbundle`）不带任何 define，
/// 因此**不会**把示例对话带进线上包；`build_artifacts.sh` 也不传这个参数。
///
/// 出图命令（走测试渲染器，不需要真机）：
/// ```
/// flutter test test/promo_shots_test.dart --update-goldens --dart-define=PROMO_SHOTS=true
/// ```
library;

const bool kPromoShots = bool.fromEnvironment('PROMO_SHOTS');

/// 同声听译演示对话：中 → 英，模拟一场展会问路。
const List<({String src, String mt})> kPromoListenBubbles = [
  (src: '你好，很高兴认识你。', mt: 'Hello, nice to meet you.'),
  (src: '我们的展位在 3 号馆 B12。', mt: 'Our booth is at Hall 3, B12.'),
  (src: '这份资料可以先发我邮箱吗？', mt: 'Could you email me the brochure first?'),
];

/// 面对面演示对话：左右交替，体现「各说母语」的双向能力。
const List<({bool right, String src, String mt, String lang})> kPromoFaceRows = [
  (right: false, src: '请问洗手间在哪里？', mt: 'Where is the restroom?', lang: 'en'),
  (right: true, src: 'The restroom is around the corner.', mt: '洗手间就在拐角处。', lang: 'zh'),
  (right: false, src: '这个多少钱？', mt: 'How much is this?', lang: 'en'),
  (right: true, src: 'Twenty dollars, and I can take card.', mt: '二十美元，可以刷卡。', lang: 'zh'),
];
