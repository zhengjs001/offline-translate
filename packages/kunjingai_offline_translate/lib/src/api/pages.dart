/// 8 屏页面类的**对外别名**。
///
/// 为什么需要这一层：
///   1. 包内类名是 `TextPage` / `HomePage` 这种无前缀的通用名，直接导出会与
///      客户 App 里的同名类撞车（`ContactPage` 尤其常见）；
///   2. 但客户「自己画首页、只 push 页面」这条路径（方案文档 §6.2 写法三）又必须
///      拿到这些类 —— 否则只能 import `host.dart`，那是随时会变的内部面。
///
/// Dart 的类别名可以直接当构造器用：
///
/// ```dart
/// typedef KunjingAiTextPage = TextPage;
/// const KunjingAiTextPage();            // 就是 TextPage 实例
/// KunjingAiTextPage() is TextPage;      // true
/// ```
///
/// 所以别名不引入任何运行期成本，也不影响 `is` 判断与 `kunjingAiPageOf` 的返回值类型。
///
/// **为什么只有 8 个**：白噪音、我的、关于、联系、协议这 5 屏是译了么自家
/// App 的壳，已经从 SDK 搬走（见 `flutter_app/lib/features/`）。客户拿到的是
/// 离线翻译能力，不该拿到别人的设置页和隐私政策页 —— 那些页里写的是我们的
/// 公司名和客服邮箱，客户拿去只会困惑。
///
/// 维护约定：**页面增删要同步改这里**（`test/sdk_contract_test.dart` 会校验别名
/// 与页面表覆盖同一批屏幕，漏了或指错都会红）。
library;

import '../features/camera/camera_page.dart';
import '../features/face/face_page.dart';
import '../features/history/history_detail_page.dart';
import '../features/history/history_page.dart';
import '../features/home/home_page.dart';
import '../features/listen/listen_page.dart';
import '../features/resources/resources_page.dart';
import '../features/text/text_page.dart';

typedef KunjingAiHomePage = HomePage;
typedef KunjingAiListenPage = ListenPage;
typedef KunjingAiTextPage = TextPage;
typedef KunjingAiFacePage = FacePage;
typedef KunjingAiCameraPage = CameraPage;
typedef KunjingAiResourcesPage = ResourcesPage;
typedef KunjingAiHistoryPage = HistoryPage;
typedef KunjingAiHistoryDetailPage = HistoryDetailPage;
