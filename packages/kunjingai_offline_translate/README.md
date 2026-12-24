# 昆靖 AI 离线翻译 SDK（`kunjingai_offline_translate`）

把「译了么」的**8 屏翻译能力**与端侧引擎（离线 ASR / 离线 TTS / 离线机器翻译 / ML Kit 文字与拍照）
打成一个 Flutter 包。客户 App 加一条依赖、写十行代码，就有离线翻译能力 —— 不需要写原生、
不需要配路由、不需要往自己的 `AndroidManifest.xml` 抄权限。

**平台支持（v0.1.10）。** Android 与 iOS 均为 8 屏可用。两端都接了系统通道（电量 / 网络 /
通知 / 后台下载保活）与 ML Kit 文字、拍照翻译；iOS 语音两屏（同传 / 面对面）自 0.1.2 起
也已开放 —— 录音走 `record_darwin`，中文 TTS 走 `KokoroTtsEngine`，不依赖原生桥，
`voiceSupported == true`。**iOS 侧尚未完成真机全量验收**，客户要接 iOS 请先与我们确认
（详见 `产品需求/doc/09-SDK交付说明.md`）。

---

## 三步接入

### 1. 加依赖

```yaml
# 客户 App 的 pubspec.yaml
dependencies:
  flutter:
    sdk: flutter
  kunjingai_offline_translate:
    path: ../kunjingai_offline_translate   # 换成你放 SDK 的相对/绝对路径
```

```bash
flutter pub get
```

不需要往 `dependencies` 里再补任何东西：SDK 的依赖（ORT、record、camera、ML Kit……）
会跟着解析进来。

### 2. 启动时初始化

```dart
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 不联网也能起来：目录不可用 / 索引解析失败 / 没网，一律降级成
  // 「资源页显示未下载」，不会抛给你。重复调用幂等。
  await KunjingAiTranslateKit.initialize();

  // 外观只有三项可调：主色、字号刻度、深浅色。
  KunjingAiTranslateKit.configure(
    brand: const KunjingAiBrand(accent: Color(0xFF2F6BE4), fontScale: 1.0),
  );

  runApp(const MyApp());
}
```

### 3. 包一层状态作用域 + 摆入口

```dart
class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      // 界面语言跟着宿主切：宿主改 locale 即可，SDK 文案自动跟随（14 种）。
      // 想跟随系统就删掉 locale 这一行，或传 platformDispatcher.locale。
      locale: const Locale('zh'),
      supportedLocales: KunjingAiTranslateKit.supportedLocales,
      localizationsDelegates: KunjingAiTranslateKit.localizationsDelegates,
      // 刻意不需要 onGenerateRoute —— SDK 自带页面表，六宫格自己跳
      home: KunjingAiTranslateKit.wrap(
        child: const Scaffold(body: KunjingAiEntryGrid()),
      ),
    );
  }
}
```

> `wrap` 放在 `MaterialApp` **里面**（`home` 或 `builder`）：里面的语言监听器
> 要读宿主解析后的 locale 才能把四个翻译屏的默认源语同步成新界面语言。
> 放在 `MaterialApp` 外面也能让 SDK 文案跟随宿主切，但这条源语联动不生效。

### 界面语言联动（14 种）

SDK 自带 14 种界面字典：简体中文 `zh`、繁体中文 `zh-Hant`、English `en`、
日本語 `ja`、한국어 `ko`、Español `es`、Português `pt`、Français `fr`、
العربية `ar`、Deutsch `de`、Italiano `it`、Русский `ru`、ภาษาไทย `th`、Tiếng Việt `vi`。
宿主切语言**只需要改自己的 `MaterialApp.locale`**（例如 `setState(() => _locale = const Locale('ja'))`），
不需要调 SDK 的任何接口；繁体要用 `const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')`。
表外语言统一回落英文（`supportedLocales` 第一项）。

到这里就完了：首页六宫格六项 → 文字翻译 / 拍照翻译 / 同传听译 / 面对面 / 资源管理 / 更多，
点进去都能用，返回栈由 SDK 接管。

> 你也可以**只取页面**，首页自己画：
> ```dart
> Navigator.of(context).push(MaterialPageRoute(builder: (_) => const KunjingAiListenPage()));
> ```
> 8 个页面都以 `KunjingAi*Page` 别名导出（`KunjingAiTextPage`、`KunjingAiFacePage`、
> `KunjingAiResourcesPage`……），全部是无参 `const` 构造。唯一例外是
> `KunjingAiHistoryDetailPage`：它读 `AppState.selectedHistory`，正常路径是从历史页
> 点进去；单独 push 会显示上一次缓存的记录。

---

## 客户 App 必须满足的条件

| 项 | 要求 | 不满足的后果 |
|---|---|---|
| `minSdkVersion` | **≥ 24** | 编译失败（AAR 声明 24） |
| `compileSdk` | **≥ 36** | 编译失败（AAR 用 36 编译） |
| ABI | 必须含 **`arm64-v8a`** | 装上起不来（原生推理库只有 arm64） |
| `packaging { jniLibs { useLegacyPackaging = true } }` | 建议开 | 客户 App 体积多约 **60 MB**（实测 101.8 → 42.0 MB，同一份代码只差这一项） |
| Flutter | **≥ 3.35**（我方 3.47.5 / Dart 3.13.4 验证） | `pub get` 阶段拒绝解析 |
| 运行时权限 | `RECORD_AUDIO`（听译 / 面对面）、`CAMERA`（拍照）、`POST_NOTIFICATIONS`（下载进度） | 对应功能静默不出声 / 不可用 |

**权限不用抄。** `INTERNET`、`FOREGROUND_SERVICE(_DATA_SYNC/_MICROPHONE)`、`WAKE_LOCK`、
`ACCESS_NETWORK_STATE` 等全部由 SDK 的 AAR 清单合并进来，客户侧零配置 —— 这是我们拿
`example/` 空壳工程反复验证过的一条。

---

## 资源包

模型**不打进 APK**，首次使用按需下载（总约 **1.36 GB**）：

| 包 | 大小 | 用途 |
|---|---|---|
| `asr` | 909 MB | 语音识别（Qwen3-ASR，28 语种） |
| `tts.all` | 450.8 MB | 语音合成（中文 Kokoro + 31 语种 Supertonic，合包） |
| `mt` int8 / int8g | 1177 MB / 732 MB | 机器翻译（按机型内存自动选档） |

- 下载源是我方自建魔搭仓库的**固定 commit**，匿名可下，客户不需要任何 token。
- 断点续传、切后台继续下（前台服务）、弱网重试、逐文件 SHA256 校验都是内置的。
- 客户不需要托管、不需要配置地址；如果要做私有化部署，见 `--dart-define=PKG_BASE_URL`。

---

## 排障：一行拿全

```dart
final report = await KunjingAiTranslateKit.diagnostics();
debugPrint(report);   // 客服让客户截图这一屏，能回答 80% 的报障
```

输出示例（字段：平台是否受支持 / 设备内存 / 各包状态与进度 / GMS / 缓存占用 / SDK 版本）：

```json
{
  "sdkVersion": "0.1.10",
  "platform": "android",
  "platformSupported": true,
  "deviceRamMb": 5867,
  "cacheSize": "1.2 GB",
  "packages": {"asr": {"status": "done", "progress": 1.0}},
  "gms": true,
  "license": null
}
```

`gms: false` ⇒ 文字翻译与拍照翻译不可用（这两条走 Google ML Kit），语音与资源下载不受影响。

---

## 边界（先说清，免得验收时争议）

- **平台能力。** Android / iOS 均可 8 屏可用（文字 / 拍照走 ML Kit pod，语音两屏走
  端侧 ASR + Kokoro TTS，`voiceSupported == true`）；iOS 真机全量验收尚未完成。
- **无授权校验。** 本期不带许可证 / 到期 / 包名白名单任何机制。交付即全量可用，靠合同约束。
- **不导出内部类型。** 包内的 `engine` / `core` / 共享组件一律不外泄，客户只拿到
  `KunjingAiBrand`、`KunjingAiGrid`、`KunjingAiTranslateKit`、`KunjingAiEntryGrid` 与 8 个页面别名。
- **不含别人的 App 壳。** 白噪音、我的、关于、联系我们、隐私协议这五屏是译了么自家 App 的
  产品，归宿主，客户包里没有它们 —— 那些页里写的是我们的公司名和客服邮箱。
- **蓝牙不进 SDK。** 客户要接硬件就实现 `DevicePort`；不接就是「没有外接设备」，首页设备卡自动降级。
- **只改外观，不改版式。** 六页的间距 / 圆角 / 布局是原型 1:1 基线，只开放主色与字号刻度。

---

## 目录

```
lib/
  kunjingai_offline_translate.dart   # 唯一 import 入口（只导出对外契约）
  src/api/                           # 配置、门面、页面别名 —— 客户唯一该看的目录
  src/engine/ src/core/              # 内部实现，随时重构，勿依赖
  src/features/                      # 8 屏（六个翻译页 + 首页 + 历史详情）
android/                             # AAR：清单、前台服务、原生通道
assets/index/stable.json             # 资源包索引（含固定 commit）
example/                             # 空壳客户工程：只有一条依赖 + 38 行 main
```

更多：`产品需求/doc/08-SDK接入文档.md`（API 全表 / 配置项 / FAQ）、
`产品需求/doc/09-SDK交付说明.md`（商务与验收口径）。
