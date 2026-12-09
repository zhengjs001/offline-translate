# google_mlkit_text_recognition（本工程 vendor 副本）

**来源**：`pub.dev` 上的 `google_mlkit_text_recognition` **1.0.3**，原样复制，只做了下面列出的改动。

## 为什么要 vendor

上游 1.0.3 的 `ios/google_mlkit_text_recognition/Package.swift` 只声明了一个 product：

```swift
.product(name: "MLKitTextRecognition", package: "google-mlkit-swiftpm")
```

而插件 Swift 代码里对中文/日文/韩文/天城文用的是条件编译：

```swift
#if canImport(MLKitTextRecognitionChinese)
    return TextRecognizer.textRecognizer(options: ChineseTextRecognizerOptions())
#else
    return TextRecognizer.textRecognizer()   // 静默回落拉丁
#endif
```

`canImport` 是 **SwiftPM target 级**判断。宿主的 `Runner` 自己链接 `MLKitTextRecognitionChinese`
**不管用**——插件这个 target 编译时看不见那个模块，`canImport` 仍为假，仍然回落拉丁识别器，
表现是「拍到了但一个字都没认出来」，且不报错。

所以必须在插件自己的 `Package.swift` 里声明这几个 product，也就是必须 vendor 一份。

## 改了什么（唯一改动）

`ios/google_mlkit_text_recognition/Package.swift` 的 target dependencies 增加四行：

```swift
.product(name: "MLKitTextRecognitionChinese",    package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionJapanese",   package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionKorean",     package: "google-mlkit-swiftpm"),
.product(name: "MLKitTextRecognitionDevanagari", package: "google-mlkit-swiftpm")
```

**Dart 代码、Swift 代码、Android 代码一行没改。** 上游已经写好了五个脚本的全部分支，
只是没声明 product 把它们链进来。

## 配套的三个前提（缺一不可）

| # | 要求 | 位置 | 漏了会怎样 |
|---|---|---|---|
| 1 | 五个 `*OCRResources.bundle` 齐全并拷进 `Runner.app` 根 | `packages/kunjingai_offline_translate/ios/OCRVendor/`，由 `ios/Podfile` 的 `Copy MLKit OCR models` 阶段拷贝 | 创建识别器时抛 `Invalid model path.` → `abort()` 整机秒退 |
| 2 | 宿主 `pubspec.yaml` 用 `dependency_overrides` 指向本目录 | 仓库根 `pubspec.yaml` | 用的还是 pub-cache 里的原版插件，四个 product 不存在 |
| 3 | 调用侧按源语言选 script | `MlkitOcrService` / `recognizeBytes` | 只链不用，全部请求仍走同一个识别器 |

## 升级步骤（每次升级上游都必须重做）

1. 下载新版，复制到本目录（**排除 `example/`、`test/`、`*.bundle/`**——bundle 统一放在
   `packages/kunjingai_offline_translate/ios/OCRVendor/`，仓库里不存两份）；
2. 打开 `ios/google_mlkit_text_recognition/Package.swift`，把上面四行 product 加进 target
   dependencies；
3. 确认 `pubspec.yaml` 的 `dependency_overrides` 路径仍然有效；
4. 检查新版是否**已经自己声明**了这四个 product —— 如果上游修了，删掉本文件、删掉
   override、改用 pub 版本；
5. 重新构建，确认 `Runner.app` 根目录有 5 个 `*OCRResources.bundle`。

> 第 4 步别跳过。上游一旦支持，继续 vendor 只会让我们落后于修 bug 的版本。

## 上游未支持的原因

插件 1.0.3 的 README 写着：

> on iOS only the Latin character set is currently supported; … Recognizing other scripts
> on iOS (Chinese, Devanagari, Japanese, Korean) is **not supported yet**: if you request
> one of them, the plugin gracefully falls back to the Latin recognizer.

`pub.dev` 上最新就是 1.0.3（2026-12 查证），上游没修，等不到。
