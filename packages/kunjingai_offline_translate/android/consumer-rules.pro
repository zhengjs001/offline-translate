# ===========================================================================
# 昆靖 AI 离线翻译 SDK —— 随 AAR 下发的 R8/ProGuard 规则
# ===========================================================================
# 这些规则会通过 consumerProguardFiles 自动合并进宿主 App 的 release 构建，
# 客户不需要在自己的 proguard-rules.pro 里抄任何一行。
#
# 为什么必须随包下发：下面三个库都是「原生侧按类名 / 方法名反射」的实现，
# R8 一裁就炸，而且**只在 release 崩**——debug 与单测全部正常，回归很难测出来。
# 本工程自己已经在 sherpa 上踩过一次：类被裁 → JNI FindClass 失败 →
# 未处理异常 → SIGABRT 闪退（现象是「一进同传听译页面就退回桌面」）。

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

# ---------------------------------------------------------------------------
# sherpa-onnx（Kokoro / MeloTTS 中文播报）
# ---------------------------------------------------------------------------
# 和上面是同一个坑，而且真的踩过：MeloTtsBridge 只依赖 OfflineTts /
# OfflineTtsConfig 这几个类型，R8 判定其余配置类「没人用」，把
# OfflineTtsModelConfig 混淆并裁掉了。原生侧 OfflineTts.newFromFile 里写死了
# FindClass("com/k2fsa/sherpa/onnx/OfflineTtsModelConfig")，找不到就抛
# ClassNotFoundException → JNI 检测到未处理异常 → SIGABRT，进程直接死。
# logcat 关键行：Abort message: 'JNI DETECTED ERROR: fid == null'
#                Caused by: java.lang.ClassNotFoundException: ...OfflineTtsModelConfig
# 所以整个包必须保留，连字段名都不能动（JNI 按名字 + 签名取字段）。
-keep class com.k2fsa.sherpa.onnx.** { *; }
-dontwarn com.k2fsa.sherpa.onnx.**

# sherpa 的 generateWithCallback 是第二个坑，结论是**别用**：
# 原生侧拿到回调对象后按 `invoke([F)Ljava/lang/Integer;` 去 GetMethodID，
# release 包下这个方法名会被 R8 改掉（lambda 变成 $$ExternalSyntheticLambda 后
# 连 `-keepclassmembers ... implements Function1` 也兜不住，实测），于是
#   Abort message: 'No pending exception expected:
#    java.lang.NoSuchMethodError: no non-static method "Lj;.invoke([F)Ljava/lang/Integer;"'
# 现在 MeloTtsBridge 改走无回调的 generate()，中断靠「按句判 cancelled」保证，
# 这条路不经过任何按名反射，也就不再需要额外 keep 规则。
# 如果将来非要恢复逐帧中断，回调必须写成具名类并单独 -keep class <那个类> { *; }。
