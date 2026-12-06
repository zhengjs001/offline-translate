/// 13 屏页面类的**对外别名**。
///
/// 为什么需要这一层：
///   1. 包内类名是 `TextPage` / `ContactPage` / `HomePage` 这种无前缀的通用名，
///      直接导出会与客户 App 里的同名类撞车（`ContactPage` 尤其常见）；
///   2. 但客户「自己画首页、只 push 页面」这条路径（方案文档 §6.2 写法三）又必须
///      拿到这 13 个类 —— 否则只能 import `host.dart`，那是随时会变的内部面。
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
/// 维护约定：**页面增删要同步改这里**（`test/sdk_contract_test.dart` 会校验别名
/// 与页面表覆盖同一批屏幕，漏了或指错都会红）。
library;

import '../features/about/about_page.dart';
import '../features/about/contact_page.dart';
import '../features/camera/camera_page.dart';
import '../features/consent/consent_page.dart';
import '../features/face/face_page.dart';
import '../features/history/history_detail_page.dart';
import '../features/history/history_page.dart';
import '../features/home/home_page.dart';
import '../features/listen/listen_page.dart';
import '../features/me/me_page.dart';
import '../features/noise/noise_page.dart';
import '../features/resources/resources_page.dart';
import '../features/text/text_page.dart';

typedef KunjingAiHomePage = HomePage;
typedef KunjingAiNoisePage = NoisePage;
typedef KunjingAiMePage = MePage;
typedef KunjingAiListenPage = ListenPage;
typedef KunjingAiTextPage = TextPage;
typedef KunjingAiFacePage = FacePage;
typedef KunjingAiCameraPage = CameraPage;
typedef KunjingAiResourcesPage = ResourcesPage;
typedef KunjingAiHistoryPage = HistoryPage;
typedef KunjingAiHistoryDetailPage = HistoryDetailPage;
typedef KunjingAiAboutPage = AboutPage;
typedef KunjingAiContactPage = ContactPage;
typedef KunjingAiConsentPage = ConsentPage;
