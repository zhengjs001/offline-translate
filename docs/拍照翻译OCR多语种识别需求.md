# 拍照翻译 OCR 多语种识别需求

> 状态：待评审 ｜ 范围：`packages/kunjingai_offline_translate` + 宿主 iOS / Android 构建配置 ｜ 最后更新：2026-12-08
>
> 目标：把 ML Kit Text Recognition v2 的**全部 5 个脚本包**接进工程，使拍照翻译在「一切引擎能识别的文字」上都可用，而不只是拉丁文字或中日韩。

## 1. 背景

拍照翻译当前**只能识别拉丁文字**。中文、日文、韩文、天城文（印地/马拉地）都不会崩溃、不会报错，而是**返回空文本**——界面上表现为「拍到了，但一个字都没认出来」。

断点有四处，缺任何一处都做不到：

| 环节 | 现状 | 后果 |
|---|---|---|
| 引擎链接 | iOS 只链 `MLKitTextRecognition`（拉丁） | 请求其他脚本时插件里 `#if canImport(...)` 为假，静默回落拉丁识别器 |
| 模型权重 | 主包根只有 `LatinOCRResources.bundle` | 即使链上了模块，缺模型会在创建识别器时抛 `NSException`（`Invalid model path.`）→ `abort()` 秒退 |
| 调用分发 | `recognizeBytes()` 不传 script，恒取默认 `'cjk'` | `latin` 分支是死代码；用户选的源语言只影响翻译，不影响识别器 |
| Android 依赖 | `text-recognition-{chinese,japanese,korean,devanagari}` 在插件里全是 `compileOnly` | 项目只补了 chinese，选其余脚本会 `NoClassDefFoundError` |

### 1.1 iOS 为什么是空的

`packages/kunjingai_offline_translate/ios/kunjingai_offline_translate.podspec:44-45` 写得很明确：

> ⚠️ 中文/日文/韩文识别器在当前插件版本里**没有链接**（二进制里没有 `ChineseTextRecognizerOptions`，插件走 `#else` 回落 Latin），故此处只带 Latin 模型。

这是 build 24/25 秒退（`Runner +0x1dae408` 抛 `Invalid model path.`）的修复代价：少带模型就不会在创建识别器时抛异常。**当时换来的是不崩，代价是所有非拉丁文字能力归零**，而这个代价一直没有被补回来。

上游插件 1.0.3 的 README 也是同一口径：

> **Platform note:** on iOS only the Latin character set is currently supported; … Recognizing other scripts on iOS (Chinese, Devanagari, Japanese, Korean) is **not supported yet**: if you request one of them, the plugin gracefully falls back to the Latin recognizer.

注意它说的是「插件没声明」，不是「做不到」——见 §1.2。

### 1.2 反直觉的事实：代码早就在包里了

`MLKitTextRecognitionCommon` 是一个 **58 MB 的单个 arm64.o**，五个脚本的共享引擎全在里面，而且**已经全量链进 `Runner` 了**。

判据（`nm -a build/ios/iphoneos/Runner.app/Runner`）：

| 脚本 | 符号数 | 说明 |
|---|---|---|
| Latin | 2352 | 已链接，预期 |
| Japanese / Korean | **761** | **从未链接，但符号在** |
| Devanagari | **31** | 同上 |

ObjC 类与 C++ 静态注册不会被 dead-strip，所以这份代码一直在 167 MB 的 `Runner` 里，只是没有入口调用。真正缺的只有两样：每个脚本 **约 4 KB** 的 `MLK*TextRecognizerOptions` 壳子，和模型权重文件。

> 这推翻了「每脚本约 38 MB」的直觉——那是 CocoaPods 全量静态链接的口径，在本项目的 SPM 拆包结构下不成立。

## 2. 目标与非目标

**目标**

1. ML Kit 全部 5 个脚本包（Latin / Chinese / Japanese / Korean / Devanagari）在 iOS 与 Android 双侧可用。
2. 按源语言分发到正确的识别器，而不是恒用中文识别器。
3. 任何一条链路缺件都在**构建期**失败，不允许拖到运行期变成崩溃或静默空结果。
4. 体积增量可控（iOS ipa ≤ +5 MB）。
5. 对引擎原理上不支持的语种，**显式告知用户**，不再用空结果冒充「识别中」。

**非目标**

- 不覆盖 ML Kit 没有脚本模型的 17 种文字（见 §3.2）。
- 不引入第三方 OCR 引擎（Tesseract / PaddleOCR 等），那是另一个量级的工程。
- 不改上游插件仓库、不提 PR；本工程内 vendor 一份。
- 不改变现有 `OcrBlock` 的行级切分、包围盒归一化与竖排方向逻辑。

## 3. 能力边界（先定清楚，避免验收时吵架）

### 3.1 引擎侧上限

ML Kit Text Recognition v2 按**文字系统**分了 5 个脚本包，官方 Supported 语言共 **36 种**：

| 脚本包 | 官方语言数 | 具体 |
|---|---|---|
| Latin | 30 | af, sq, ca, hr, cs, da, nl, en, et, **fil**, fi, fr, de, hu, is, id, it, lv, lt, ms, no, pl, pt, ro, sk, sl, es, sv, tr, vi |
| Chinese | 1 | 中文（简/繁同套） |
| Japanese | 1 | 日文（假名+汉字） |
| Korean | 1 | 韩文（谚文+汉字） |
| Devanagari | 3 | hi, mr, ne |

### 3.2 对照本 App 的翻译语种

**注意基数不是固定的 59 种。** 拍照页的语种表随 MT 引擎变化（`AppState.languagesFor`）：ML Kit 引擎 59 种，Qwen3 引擎 119 种。OCR 的上限不随引擎变，所以「不支持」的数量会翻倍：

| 引擎 | 拍照页可选 | 官方验证 | 能认出文本 | **完全不可能** |
|---|---|---|---|---|
| MLKit | 59 | 34 | 42 | **17** |
| Qwen3 | **119** | 34 | 约 **81** | **约 38** |

这一层必须分口径说，否则验收时必然争执：

| 口径 | MLKit 口径 | 含义 |
|---|---|---|
| **官方验证语言** | **34** | ML Kit 明确背书精度的语言，落在本 App 语种表内 |
| **脚本可识别** | **42** | 字形落在 5 个脚本包内，能认出文本，但精度无保证 |
| **原理上不可识别** | **17** | 引擎没有该文字系统的识别器，换任何配置都做不到 |

Qwen3 独有的 63 种里，约 38 种能认（30 个拉丁字母语种 + 中文变体 2 个 + 天城 6 个），另 25 种完全没有模型：7 种阿拉伯语方言、缅甸、高棉、老挝、马拉雅拉姆、僧伽罗、亚美尼亚、东意第绪、巴什基尔、哈萨克、塔吉克、鞑靼、塞尔维亚（西里尔）等。

**42 种可识别** = 29 拉丁（官方 30 种中本 App 占 29，缺 `fil`）+ 中日韩 3 + 天城 2（hi/mr）+ 8 拉丁方言（eo, tl, gl, ht, ga, mt, sw, cy——字形是拉丁，能认出来但官方未验证）。

> `tl` 与 `fil` 是同一语言的两个代码。官方验证用 `fil`，本 App 用 `tl`，故严格口径下 `tl` 不计入 34 种，但实际能认。

**17 种做不到**：

| 文字系统 | 语种 | 数量 |
|---|---|---|
| 西里尔 | ru, uk, be, bg, mk | 5 |
| 阿拉伯 | ar, fa, ur | 3 |
| 泰文 | th | 1 |
| 希伯来 | he | 1 |
| 希腊 | el | 1 |
| 格鲁吉亚 | ka | 1 |
| 孟加拉 | bn | 1 |
| 古吉拉特 | gu | 1 |
| 卡纳达 | kn | 1 |
| 泰米尔 | ta | 1 |
| 泰卢固 | te | 1 |
| **合计** | | **17** |

这 17 种**不是没装模型，是引擎没有**。需要产品决定：拍照页对这些语种显式提示「本语种暂不支持拍照识别」（建议），还是干脆隐藏拍照入口。**不能继续用空结果冒充识别中**——用户会以为是自己拍歪了，反复重拍。

## 4. 方案

### 4.1 三条路线

| 路线 | 做法 | 代价 | 结论 |
|---|---|---|---|
| **A. 补 product** | vendor 插件，`Package.swift` 加四个 product；模型经 `OCRVendor` 铺到主包根 | 4 行 SPM + Podfile 小段 + 7 MB 模型 | **采纳** |
| B. 自建 iOS 通道 | 宿主/SDK 自己写 Swift + MethodChannel 调 MLKit | 需重写 box 归一化，与插件 Dart API 并存 | 仅当 SDK 要交付时才值得 |
| C. 换系统 Vision | `VNRecognizeTextRequest` + `recognitionLanguages` | 零依赖零体积，但结果结构不同、双端引擎不一致 | 备选，见 §9 |

### 4.2 为什么必须改插件

`#if canImport(...)` 是 **SwiftPM target 级**判断。宿主的 `Runner` 就算链接了 `MLKitTextRecognitionChinese`，插件那个 target 编译时也看不见它——`canImport` 仍为假、仍走 `#else` 回落 Latin。

所以只能在插件自己的 `Package.swift` 的 `target.dependencies` 里声明。这也是上游作者「只带 Latin」能一直生效的原因。

## 5. 功能需求

### FR-1 iOS 链接四个脚本模块

vendor `google_mlkit_text_recognition` 1.0.3 到 `third_party/`，在 `ios/google_mlkit_text_recognition/Package.swift` 的 target dependencies 里补：

```swift
.product(name: "MLKitTextRecognitionChinese",    package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionJapanese",   package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionKorean",     package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionDevanagari", package: "google-mlkit-swiftpm")
```

宿主 `pubspec.yaml` 用 `dependency_overrides` 指到本地 path。

- vendor 时**剔除** `Sources/*.bundle`（模型统一由 `OCRVendor` 管，避免仓库里存两份）。
- 插件 Swift 代码**一行不改**：`GoogleMlKitTextRecognitionPlugin.swift` 里五个脚本分支（`case 0..4`）与对应的 `#if canImport` 都已存在，`canImport` 变真即自动走对分支。
- 必须写 `third_party/.../README.md` 说明改动点，否则下次升级必然丢。

### FR-2 模型权重进包 + 构建期硬校验

`packages/kunjingai_offline_translate/ios/OCRVendor/` 增加四份（源文件在 pub-cache 的同版本包里，无需下载）：

| 文件 | 未压缩 |
|---|---|
| `ChineseOCRResources.bundle` | 2008 KB |
| `JapaneseOCRResources.bundle` | 1904 KB |
| `KoreanOCRResources.bundle` | 1812 KB |
| `DevanagariOCRResources.bundle` | 1460 KB |
| **新增合计** | **7184 KB（约 7.0 MB）** |

`ios/Podfile` 的 `Copy MLKit OCR models` 阶段由「拷一个 Latin」改为**循环拷五个**，任一缺失即 `exit 1`：

```
error: 找不到 DevanagariOCRResources.bundle，拍照翻译识别印地语时会在创建识别器时崩溃
```

这条校验是**硬要求**。build 24/25 的教训就是**缺模型 → 创建识别器抛异常 → 整机秒退**，而 Dart 侧完全看不到异常。

> 五个 bundle 里有大量同名共享文件（`tflite_script_detector_0.3.*`、`tflite_langid.tflite`、`tflite_lstm_recognizer_latin_0.3.*`），**不能合并成一个**——MLKit 按 bundle 名 + Info.plist 寻找资源目录，合并后模型路径解析会失败，正是 `Invalid model path.` 的成因。

### FR-3 Android 补三个依赖

`packages/kunjingai_offline_translate/android/build.gradle.kts:67` 现只有 chinese，补：

```kotlin
implementation("com.google.mlkit:text-recognition-japanese:16.0.1")
implementation("com.google.mlkit:text-recognition-korean:16.0.1")
implementation("com.google.mlkit:text-recognition-devanagari:16.0.1")
```

版本必须与插件 `compileOnly` 声明的 16.0.1 一致，否则运行期 `NoClassDefFoundError`。Android 侧模型由 AAR 自带，**不需要**再放 `OCRResources.bundle`。

代价：Android APK 每个脚本约 +3 MB（AAR 内含 tflite 模型），三个共约 +9 MB，比 iOS 贵。

### FR-4 按源语言分发识别器

`OcrService.recognizeBytes` 增加语言参数，`MlkitOcrService` 五分支：

| 源语言 | 识别器 |
|---|---|
| `zh`（`zh-Hant` 归入同一套） | `TextRecognitionScript.chinese` |
| `ja` | `TextRecognitionScript.japanese` |
| `ko` | `TextRecognitionScript.korean` |
| `hi` / `mr` | `TextRecognitionScript.devanagiri` |
| 其余全部（含 17 种不支持的） | `TextRecognitionScript.latin` |

**必须注意的坑**：上游 Dart 枚举把天城文拼成了 **`devanagiri`**（少一个 `a`），`enum TextRecognitionScript { latin, chinese, devanagiri, japanese, korean }`。Swift 侧是 `DevanagariTextRecognizerOptions`（拼写正确）。写错会编译不过，而错误信息会指向一个「看起来不存在」的常量。

其余要点：

- 五个识别器字段**惰性创建**、`dispose()` 时全部 `close()`。不做常驻预热——iOS 内存预算里 ASR/TTS/MT 已经吃满，OCR 只在拍照页活着。
- 但**同一页面内缓存**已创建的识别器：一次拍照只创一次，连续拍多张复用，避免每张都付几百毫秒加载成本。
- `camera_page.dart:513` 的调用改为传当前语种对的源语言（`langPair(AppRoutes.camera).$1`）。
- `recognizeWithScript(imagePath, {String script = 'cjk'})` 的字符串入参统一换成语言代码。`'cjk'` 这个值是错的语义锚点——它同时代表中日韩，而三者现在有独立模型，保留它只会继续埋错。

### FR-5 空结果兜底重试

按语言分发后，**源语言选错就是硬失败**（用户把 `zh→en` 的源语言留着去拍英文招牌）。五个识别器全在位，兜底策略如下：

| 主识别器 | 空结果时重试 |
|---|---|
| `latin` | `chinese`（覆盖中英混排、日文汉字部分） |
| `chinese` | `latin` |
| `japanese` / `korean` | `latin` |
| `devanagiri` | `latin` |

- **只重试一次**。每多跑一次识别，拍照到出字的时间就多一倍，长尾体验会明显变差。
- 只在「blocks 为空」时重试，不覆盖「识别到了但很乱」（换识别器也救不了）。
- 重试结果不额外提示用户，但要 `DiagLog` 记一条 `ocr.fallback`（含主/备脚本），便于线上统计源语言选错的比例——这个数据能直接指导拍照页默认语言该改成什么。
- 不做的方向：靠「脚本检测自动选识别器」。ML Kit 内部确实带 `tflite_script_detector_0.3`，但**没有公开 API** 暴露检测结果，只能靠 `TextRecognizerOptions` 指定脚本。想自动选就得自己写检测器，不在本期。

### FR-6 不支持语种的显式提示

17 种无模型语种在拍照页进入识别前就拦掉（与听译页 `ensureLangPacksReady` 的「点麦即拦」保持一致的产品逻辑，不要等用户拍完才说）：

- 判定来源：`languages.dart` 里加一个「OCR 支持」标记，而不是在页面里硬编码语种列表。
- 交互：源语言命中不支持集合时，拍照按钮置灰 + 一行说明「该语种暂不支持拍照识别，可改用文字翻译」。
- 这是 FR-2 之外的第二道防线：FR-2 防崩，FR-6 防「静默空结果」。

### FR-7 识别结果语种标注

`OcrBlock.rtl` 已按 `languagesAreRtl(langs)` 判断。五个脚本加入后需要确认：各识别器返回的 `recognizedLanguages` 是否仍能正确标注，否则 RTL 判断与译文排版方向会错。

验收时用「中文图 + 阿拉伯语图」各一张做对照（阿拉伯语走 latin 识别器，预期文本乱但不应误判方向）。

## 6. 体积与内存

| 项 | 未压缩（.app 内） | ipa 内（压缩率 68.5%） |
|---|---|---|
| 新增四套模型 | **7.0 MB** | **约 4.8 MB** |
| 四个 xcframework 存根 | 16 KB | 16 KB |
| **`Runner` 二进制** | **≈ 0** | ≈ 0 |
| **iOS 合计** | **约 7.0 MB** | **约 4.8 MB** |

依据：`MLKitTextRecognition{Chinese,Japanese,Korean,Devanagari}.xcframework` 的 arm64 静态库各只有 4032 / 4056 / 4016 / 4032 字节，且 Common 已全量在包内（§1.2）。

**实测**（2026-12-08 本地构建）：`Runner` 二进制 167 MB **未变**，`.app` 189 → **196 MB**（+7 MB），ipa 61 → **66 MB（+5 MB）**。与预估一致，距蒲公英 100 MB 上限仍有充足余量。

Android 侧独立计算：三个新 AAR 约 +9 MB（APK 内，不可压缩）。

**内存**：模型在包内只占盘；运行时每创建一个识别器才加载对应权重。五个识别器同时持有会叠加，因此按 FR-4 惰性创建 + 页面退出 `dispose`，稳态最多 2 个（主 + 重试）。

## 7. 验收标准

1. 用中文、日文、韩文、印地语各一张实拍图，识别出的文本与图面一致（不允许「部分识别」当通过）。
2. 用英文、越南语图各一张，确认切到 latin 后精度未退化。
3. `Runner.app` 根目录同时存在 **5 个** `*OCRResources.bundle`；缺任一份，构建必须失败而不是产出包。
4. 删掉 `DevanagariOCRResources.bundle` 后构建**失败**（反证 FR-2 的校验真的生效）。
5. 源语言分别为 `zh` / `ja` / `ko` / `hi` / `en` 时，`DiagLog` 能看到对应识别器被创建（不是全部走同一个）。
6. 源语言设为 `zh` 却拍英文图：兜底重试后能出结果；`DiagLog` 有 `ocr.fallback`。
7. 源语言设为 `ru`：拍照入口置灰并给出提示，**不产生空结果界面**。
8. 连续进拍照页 10 次并各拍 3 张，内存不单调上涨（`memFootprintMb` 对照自检页）。
9. 无 `Invalid model path` 崩溃；`crashes_and_spins` 中本版本 0 份相关 `.ips`。
10. ipa 体积增量 ≤ 5 MB。
11. Android 端 `zh` / `ja` / `ko` / `hi` 四语种均可识别，无 `NoClassDefFoundError`。

## 8. 分期

| 期 | 内容 | 依赖 |
|---|---|---|
| P0 | FR-1 插件四 product、FR-2 五模型与 Podfile 校验、FR-3 Android 三依赖 | 无 |
| P1 | FR-4 按源语言分发（含 `OcrService` 签名调整、`devanagiri` 拼写） | P0 |
| P2 | FR-5 空结果兜底 + `DiagLog` 埋点、FR-6 不支持语种提示、FR-7 RTL 复核 | P1 |

P0 与 P1 必须一起发。只做 P0 的话，调用仍恒传中文识别器，其余四套模型装了也用不上；只做 P1 的话，iOS 上会从「静默空结果」变成「创建识别器抛异常秒退」。

P2 里 FR-6 最容易被砍，但它是唯一能阻止「用户对着俄文菜单反复重拍」的东西，建议不要砍。

## 9. 未决与风险

| 项 | 说明 |
|---|---|
| **SDK 交付面** | `dependency_overrides` 写在宿主 `pubspec.yaml`，客户拿到的仍是原版插件，五个脚本照样不可用。若 SDK 要交付，正解是路线 B（SDK 内自建 iOS OCR 通道），工作量另排 |
| **vendored 插件升级** | 升级 `google_mlkit_text_recognition` 时必须把这 4 行 product 合并进新版，否则静默退回「只能认拉丁」。建议在插件 README 和 `pubspec.yaml` 注释两处都写明 |
| **42 vs 34 的对外口径** | 对外建议说「支持 34 种语言」，不要说 42——那 8 种拉丁方言（eo/tl/gl/ht/ga/mt/sw/cy）官方未验证精度，承诺了会被投诉 |
| **17 种语种的产品处理** | 见 §3.2 与 FR-6。需要产品明确是提示还是隐藏入口 |
| **源语言默认 `zh`** | 拍照页默认 `zh → en`，但实际场景更多是拍外文翻中文。用户不改源语言时，FR-5 的兜底能救，但每次多跑一次识别（延迟翻倍）。是否把默认源语言改成「上次使用的语种」，需产品决定 |
| **仓库体积** | 7.0 MB 模型进 git，永久留在历史。不可避免——不放进去，客户拿到 SDK 就没有模型。需在 README 说明来源（插件 1.0.3 自带，与 MLKit 9.0.3 配套） |
| **Android 包体** | 三个 AAR 约 +9 MB，比 iOS 贵一倍多。如果 Android 只是内部测试、iOS 才是主战场，可先只补 iOS |
| **并行改动** | 调研期间工作区有 80 个文件被另一会话改动，含 `camera_page.dart` / `mlkit_engine.dart`。实施前需确认那批改动已落地，否则会撞车 |
| **实际二进制增量** | §6 的「≈ 0」基于符号共链的推断（天城文 31 符号在包内）。仍需一次构建用 `ls -l Runner` 对比确认；若增长超出预期，优先检查是否引入了第二份 MLKit 静态库 |

## 10. 实施记录（2026-12-08）

### 已落地

| 项 | 文件 |
|---|---|
| FR-1 四个 product | `third_party/google_mlkit_text_recognition/ios/…/Package.swift` |
| vendor 说明 | `third_party/google_mlkit_text_recognition/VENDOR_NOTES.md` |
| FR-1 override | 仓库根 `pubspec.yaml` 的 `dependency_overrides` |
| FR-2 四套模型 | `packages/kunjingai_offline_translate/ios/OCRVendor/` |
| FR-2 五套循环 + 硬校验 | `ios/Podfile` |
| FR-3 Android | `packages/kunjingai_offline_translate/android/build.gradle.kts` |
| FR-4 分发 + 兜底 | `mlkit_engine.dart`（`scriptForLang` / `fallbackFor`）、`translator_engine.dart`（接口加 `lang`）、`camera_page.dart`（传源语种） |
| FR-6 置灰 | `languages.dart`（`ocrSupported`）、`camera_page.dart`（按钮 + 提示行）、`app_strings.dart` |
| 测试 | `test/ocr_script_test.dart`（13 条） |

### 构建期踩到的两个坑（下次别再重复）

1. **同名 build phase 被 `next` 跳过 → Podfile 改了不生效。**
   原 Podfile 写的是 `next if target.shell_script_build_phases.any? { |p| p.name == 'Copy MLKit OCR models' }`。
   因为 phase 早就存在（只拷 Latin 那一版），新脚本**根本没进 pbxproj**，构建照样成功、照样只拷一份 Latin，
   但四个新识别器已在二进制里 —— 这是最坏的组合：能创建识别器、却找不到模型，运行期必崩。
   已改成「存在则更新 `shell_script`」。**判据**：`grep BUNDLES= ios/Runner.xcodeproj/project.pbxproj` 要能查到四个新名字。

2. **`flutter build ios` 的 SPM 解析超时，不代表依赖坏了。**
   加了 4 个 product 后包图变化，SPM 需要**重新解析**（不能复用旧 checkout），14 秒就报
   `Couldn't fetch updates from remote repositories:`（冒号后面是空的，没有任何细节）。
   单独跑 `xcodebuild -resolvePackageDependencies` 要 **2 分 40 秒**才结束，`EXIT=0` —— 它是在编译各包的
   `Package.swift` manifest，不是卡网络。所以遇到这个报错先单独跑一次 resolve，别急着改镜像配置。

### 实测验收

| 项 | 结果 |
|---|---|
| `.app` 根目录 `*OCRResources.bundle` | **5 个**（Latin 772K / Chinese 2.0M / Japanese 1.9M / Korean 1.8M / Devanagari 1.4M） |
| 二进制里的识别器符号 | `Chinese/Japanese/Korean/DevanagariTextRecognizerOptions` 各 2 个，**全部链接成功** |
| `Runner` 二进制 | 167 MB，**未变**（验证了 §1.2 的「代码早就在包里」） |
| ipa | 61 → **66 MB（+5 MB）** |
| 装机 | iPhone XS 安装并启动成功，未出现 `Invalid model path` |
