# ===========================================================================
# 昆靖 AI 离线翻译 SDK —— 随 AAR 下发的 R8/ProGuard 规则
# ===========================================================================
# 这些规则会通过 consumerProguardFiles 自动合并进宿主 App 的 release 构建，
# 客户不需要在自己的 proguard-rules.pro 里抄任何一行。
#
# 为什么必须随包下发：下面三个库都是「原生侧按类名 / 方法名反射」的实现，
# R8 一裁就炸，而且**只在 release 崩**——debug 与单测全部正常，回归很难测出来。
# 本工程自己踩过一次：R8 把一个 TTS 运行时的配置类裁掉 → JNI FindClass 失败 →
# 未处理异常 → SIGABRT 闪退（现象是「一进同传听译页面就退回桌面」）。那个库已随
# MeloTTS 一起移除，但教训对下面这几个库同样适用。

# ---------------------------------------------------------------------------
# ML Kit 文本识别：可选脚本识别器豁免
# ---------------------------------------------------------------------------
# google_mlkit_text_recognition 的 build.gradle 用 compileOnly 声明了四个语种包：
#   text-recognition-chinese / -devanagari / -japanese / -korean
# 只有集成方 implementation 引入的才会打进包。本 SDK 的 OCR 只走中文脚本
# （含日/韩共用中文识别器），已在 build.gradle.kts 里显式引入 chinese；
# 日/韩/天城文运行期永不加载。
# 但插件字节码里仍有对这些类的静态引用，R8 全模式会报 Missing class 直接失败。
# 这三个包不需要，故统一豁免；chinese 是真实依赖，不能豁免。
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# ---------------------------------------------------------------------------
# ML Kit 通用保留规则
# ---------------------------------------------------------------------------
# ML Kit 通过反射加载模型与组件，类名 / 方法名混淆会导致运行期初始化失败。
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_text** { *; }
-dontwarn com.google.mlkit.**

# ---------------------------------------------------------------------------
# ONNX Runtime（ASR / Supertonic TTS 原生推理）
# ---------------------------------------------------------------------------
# flutter_onnxruntime 通过 JNI 调用 ai.onnxruntime.**，类名被 R8 混淆后
# 原生侧按名字找不到类，初始化直接崩。保留整个包。
-keep class ai.onnxruntime.** { *; }
-dontwarn ai.onnxruntime.**
