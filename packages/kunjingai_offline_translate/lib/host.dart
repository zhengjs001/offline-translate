/// 宿主专用导出面（`译了么` 自己用）。
///
/// 为什么单独开一个入口文件，而不是把宿主要用的内部件全塞进主入口：
/// 主入口是**给客户的契约**，改它等于破坏客户编译；宿主需要的东西（六页、
/// `AppState` 状态、`AppNav` 守卫、下载引擎装配、资源包索引、设备探测、界面
/// 文案、主题基线）客户大多不直接用，而且我们会随自家 App 的迭代频繁改它们。
/// 两个入口 = 两条改动通道。
///
/// ```dart
/// import 'package:kunjingai_offline_translate/host.dart';
/// ```
///
/// 这里导出的是「宿主装配 App 需要的全部」：路由常量、六页与配套设施页、
/// 状态与导航、下载引擎、i18n、主题。客户应当只用主入口
/// `kunjingai_offline_translate.dart`。
library;

// 门面（宿主 main() 装配用）
export 'src/api/kunjingai_translate_kit.dart';

// 路由与转场（宿主 router 装配用）
export 'src/app/routes.dart' show AppRoutes, InstantPageRoute, SlidePageRoute;
// 主题基线（宿主 MaterialApp 用）
export 'src/app/theme.dart';
export 'src/app/tokens.dart';
// 宿主专属色板注入（译了么改版按 themeMode 调 KunjingAiTheme.apply，客户主入口不导出）
export 'src/api/kunjingai_config.dart' show KunjingAiConfig, KunjingAiPalette, KunjingAiBrand;
export 'src/api/kunjingai_theme.dart' show KunjingAiTheme;

// 状态、导航、播报、下载保活、文案
export 'src/core/app_state.dart';
export 'src/core/app_nav.dart';
export 'src/core/device_port.dart';
export 'src/core/speak_action.dart';
export 'src/core/download_foreground.dart';
export 'src/core/mic_foreground.dart';
export 'src/core/device_tier.dart';
export 'src/core/prefs.dart';
export 'src/core/languages.dart';
export 'src/core/l10n/app_strings.dart';

// 引擎装配（`main()` 里挂下载器）
export 'src/engine/model_downloader.dart';
export 'src/engine/package_index.dart';
export 'src/engine/legacy_migration.dart';
export 'src/engine/tts/tts_service.dart';

// 页面 —— 只剩「要卖的能力」。
// 白噪音 / 我的 / 关于 / 联系 / 协议五页已经从 SDK 搬到宿主
// （`flutter_app/lib/features/…`），这里不再导出它们，SDK 里也没有这些文件。
export 'src/features/home/home_page.dart' show HomePage;
export 'src/features/home/entry_grid.dart' show KunjingAiEntryGrid;
export 'src/features/listen/listen_page.dart' show ListenPage;
export 'src/features/text/text_page.dart' show TextPage;
export 'src/features/face/face_page.dart' show FacePage;
export 'src/features/camera/camera_page.dart' show CameraPage;
export 'src/features/resources/resources_page.dart' show ResourcesPage;
export 'src/features/history/history_page.dart' show HistoryPage;
export 'src/features/history/history_detail_page.dart' show HistoryDetailPage;

/// 隐藏自检页（宿主专用，不进客户契约）。
///
/// 入口在「关于」页版本号连点 7 次。iOS 这条线没有 Xcode、看不到控制台，
/// 通道是否注册、内存够不够、模型在不在盘上，全靠这一页给出实测值。
export 'src/features/diag/self_check_page.dart' show SelfCheckPage;

// ---- 宿主自建页面要用的骨架件 ----
//
// 那五页虽然搬走了，但视觉骨架（图标表、顶栏、分节标题、弹窗）是 SDK 的设计基线，
// 各画一套就会「同一个 App 里两种风格」。所以从这里拿。
// **只走 host 这条内部通道，客户主入口一个符号都没多。**
export 'src/core/app_wipe.dart';
export 'src/core/app_links.dart';
export 'src/features/shared/proto_icon.dart';
export 'src/features/shared/proto_scaffold.dart' show ProtoTopNav, ProtoBackSwipe;
export 'src/features/shared/proto_widgets.dart' show SecHeader, showProtoToast;
export 'src/features/shared/proto_dialogs.dart'
    show ProtoSheet, ProtoDialog, showGateDialog;
