# example —— 空壳客户工程

这个目录不是 Demo App，也**不是**给人看的样例。它是一个**可执行的证据**：

> 一个只有一条 `path:` 依赖 + 一个 70 行 `main.dart` 的空壳 Flutter 工程，
> 能不能编过、能不能跑起来。
>
> （`main.dart` 比最初多了几行：AppBar 上多了两个按钮，进 `skins.dart` 的
> **客户外观切换**与 `demo_panel.dart` 的**品牌调节面板 / 自检页**。那部分全是
> demo 附加件，客户的 App **不需要**它们 —— 集成必需的仍然只有
> 「加依赖 + initialize + wrap + 摆六宫格」那四步。）

能，就说明 SDK 的「零配置集成」不是嘴上说的。它替客户提前踩了这些坑：

| 客户本该操心的事 | 这里怎么做的 |
|---|---|
| 往 `AndroidManifest.xml` 抄权限 | 一行没写，11 条来自 AAR 合并 |
| 声明两个前台服务 | 没写，AAR 自带 |
| 配 `onGenerateRoute` | 没配，SDK 自带页面表 `kunjingAiPageOf` |
| 声明 `text-recognition-chinese` / sherpa jar | 没写，`dependencies {}` 是空的 |
| 配 R8 keep 规则 | 没配，`consumer-rules.pro` 随 AAR 下发 |
| 注入 `AppScope` | 没用 `wrap()` 也验证过（回落全局运行时，不崩） |

## 右上角那两个按钮是什么

### ① palette —— 换客户外观（`lib/skins.dart` + `lib/skin_sheet.dart`）

SDK 默认 + 四套真实客户参数，点一下整套界面换掉，再点任意一格进去看实际观感：

| 样本 | 主色 | 底 / 卡片 | 顶栏 | 给客户的口径 |
|---|---|---|---|---|
| **SDK 默认** | 基线绿 `#2AA88F` | 浅色（什么都不配） | SDK 画（normal） | 译了么基线，零配置的样子 |
| **VUB AI** | iOS 蓝 `#0A84FF` | `#000000` / `#1C1C1E`，无分隔线 | 只留细箭头（minimal） | 纯黑 + 系统蓝 |
| **追豆 padu** | 浅钢蓝 `#68A6C5` | `#000000` / `#191A1D`，弹窗 `#202024` | minimal | 弹窗比卡片亮一档 |
| **拍问** | 薄荷绿 `#66D4AF` | `bgGradient` 顶部暗绿→近黑（`#114638`→`#0D2D24`→`#09100E`→`#080A0A`，色标 `[0, .06, .15, .22]`）/ `#1C2023`，胶囊 `#17302A`，`line` 全透明 | minimal | 顶部一抹暗绿、大面积近黑 + 薄荷绿，全站无描边，弹窗带进出场动画 + 极简版式 |

关键不是换主色 —— **换主色只影响按钮和进度条**，界面还是亮的。深色客户要的是
`KunjingAiPalette` 那 7 个值，连卡片、弹窗、文字三级一起换。四个客户样本各只给 5~6 个值（拍问另配 `bgGradient`），
其余按派生链（`bg → panel / panel2`、`card → card2 / elevated`）自动算出来。

`追豆` 那套单独给了 `elevated: #202024`：纯黑页面上，抽屉按 `card` 派生的颜色会
「黑的贴黑」，看着像没弹出来。

### ② tune —— 品牌调节 + 自检（`lib/demo_panel.dart`）

- **品牌调节**：主色候选 / 字号刻度 0.8~1.5 / 六宫格列数 2~4、单卡高 64~180、
  间距 0~32、圆角 0~24。每拖一下都真的写进 SDK 的全局配置，下面的预览与真实页面同步
  —— 不是另画一个假预览。调参是**叠在当前皮肤之上**的，↺ 回到该皮肤原始参数
  （不是回到 SDK 基线）。
- **自检**：一键调 `KunjingAiTranslateKit.diagnostics()`，JSON 原样展示 + 复制。
  报障时客户截这一屏就能定位大半问题。

谈外观、排障都靠这两个；想验证「零配置集成」则完全不需要打开它们。

## 怎么跑

```bash
cd packages/kunjingai_offline_translate/example
flutter pub get
flutter build apk --release --split-per-abi
```

产物在 `build/app/outputs/flutter-apk/`。

> 本机（Windows + 多模块）如果报 `Could not close incremental caches ... .tab`，
> 是 `android/gradle.properties` 里的 `kotlin.incremental=false` / `org.gradle.parallel=false`
> 在起作用；这四条配置是**本机环境兜底**，客户不必抄。

## 出包后该验什么

别只看 `BUILD SUCCESSFUL` 和体积（本机遇到过「缓存把半成品原样还原」，
产物 177 个条目且没有 `AndroidManifest.xml`）：

```bash
python - <<'EOF'
import zipfile
z = zipfile.ZipFile('build/app/outputs/flutter-apk/app-arm64-v8a-release.apk')
n = z.namelist()
print('条目', len(n), '| 有清单', 'AndroidManifest.xml' in n)
print('包内资源', len([x for x in n if '/packages/kunjingai_offline_translate/' in x]))
EOF

aapt2 dump permissions build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
aapt2 dump xmltree --file AndroidManifest.xml build/app/outputs/flutter-apk/app-arm64-v8a-release.apk | grep offlinetranslate
```

`mapping.txt` 存在 = R8 确实开了；dex 里 `kunjingai/system|bg|mic|melo` 与
`OfflineTtsModelConfig`、`ai/onnxruntime` 未被改名 = keep 规则生效。

## 体积

同一份代码、只差 `android/app/build.gradle.kts` 里 `packaging { jniLibs { useLegacyPackaging = true } }` 一处：

| 配置 | arm64 体积 |
|---|---|
| 模板默认（**未**配 `useLegacyPackaging`） | **101.8 MB** |
| 配了（**本工程现在的默认状态**） | **43.0 MB**（45,125,326 字节，2026-12-06 实测） |

本工程**默认就是开着的**：这是「照抄就能用」的样板，漏了它客户第一句话就是
「你们的 SDK 让我的包翻倍」。想复现 101.8 MB 那个数，把 `app/build.gradle.kts` 里
那四行 `packaging { … }` 注释掉再 build —— 交付说明里两个数都写了，别只报小的那个。

开了之后 `.so` 压缩进 APK、安装时解压：**APK 变小、安装后占用略增**。谈客户要讲清利弊。

## iOS demo（0.1.3 起随包交付）

`example/ios/` 是同一份空壳客户工程的 iOS 版本：同样只有 `path:` 依赖 + 同一份
`lib/main.dart`，用来证明「零配置集成」在 iOS 也成立，不是只给 Android 看的截图。

**只能在 macOS + Xcode 上编译**（Windows 只负责生成/随包交付这些文件）：

```bash
cd packages/kunjingai_offline_translate/example
flutter pub get
cd ios
pod install --repo-update
cd ..
flutter build ios --release --no-codesign
# 真机跑：open ios/Runner.xcworkspace → 选 Team / 设备 → Run
```

注意：

- 最低系统 **iOS 16.0**（SDK podspec 的 `s.platform`），`project.pbxproj` 与 Podfile 已对齐。
- `Info.plist` 已配麦克风 / 相机 / 相册用途说明与 `ITSAppUsesNonExemptEncryption=false`，
  避免 TestFlight 上传被 `ITMS-90683` 打回。
- `ios/Podfile` 里的 **Copy MLKit OCR models** 构建阶段不能删：它把五个 OCR bundle
  ditto 到 App 主包根，删了拍照翻译会在运行期 `Invalid model path.` 秒退。
- iOS 语音两屏自 0.1.2 起可用（`voiceSupported == true`，录音走 `record_darwin`、
  中文 TTS 走 Kokoro），但**真机全量验收未完成**，可演示、不要写成已全机型验证。
