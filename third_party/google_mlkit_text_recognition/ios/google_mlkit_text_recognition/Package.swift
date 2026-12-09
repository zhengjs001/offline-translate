// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "google-mlkit-text-recognition",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(
            name: "google-mlkit-text-recognition",
            targets: ["google_mlkit_text_recognition"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(
            url: "https://github.com/d-date/google-mlkit-swiftpm",
            exact: "9.0.3"
        )
    ],
    targets: [
        .target(
            name: "google_mlkit_text_recognition",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "MLKitTextRecognition", package: "google-mlkit-swiftpm"),
                // ------------------------------------------------------------------
                // 本工程改动（上游 1.0.3 只有上面那一个 product）。
                //
                // 插件源码里的 `#if canImport(MLKitTextRecognitionChinese)` 是
                // **SwiftPM target 级**判断：宿主 Runner 自己链接这几个 product
                // 没用，插件这个 target 编译时看不见，canImport 为假 → 静默回落
                // 拉丁识别器（不报错、返回空文本）。所以必须在这里声明。
                //
                // 配套要求（缺一不可，否则运行期仍是空结果或直接秒退）：
                //   1. packages/kunjingai_offline_translate/ios/OCRVendor/ 下五个
                //      *OCRResources.bundle 齐全，由 ios/Podfile 的
                //      "Copy MLKit OCR models" 阶段拷进 Runner.app 根；
                //   2. Android 侧三个 AAR 由 kunjingai_offline_translate 的
                //      build.gradle.kts 声明（插件的依赖是 compileOnly）；
                //   3. 调用侧按源语言选 script（recognizeBytes 传 lang）。
                // ------------------------------------------------------------------
                .product(name: "MLKitTextRecognitionChinese", package: "google-mlkit-swiftpm"),
                .product(name: "MLKitTextRecognitionJapanese", package: "google-mlkit-swiftpm"),
                .product(name: "MLKitTextRecognitionKorean", package: "google-mlkit-swiftpm"),
                .product(name: "MLKitTextRecognitionDevanagari", package: "google-mlkit-swiftpm")
            ],
            path: "Sources/google_mlkit_text_recognition"
        )
    ]
)
