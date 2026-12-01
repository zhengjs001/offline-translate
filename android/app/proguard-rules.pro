# ---------------------------------------------------------------------------
# ML Kit 文本识别：可选脚本识别器豁免
# ---------------------------------------------------------------------------
# google_mlkit_text_recognition 的 build.gradle 用 compileOnly 声明了四个语种包：
#   text-recognition-chinese / -devanagari / -japanese / -korean
# 只有 App 侧 implementation 引入的才会打进包。本工程 OCR 只走中文脚本
# （见 lib/engine/mlkit_engine.dart 的 TextRecognitionScript.chinese），
# 已显式引入 chinese；日/韩/天城文运行期永不加载。
# 但插件字节码里仍有对这些类的静态引用，R8 全模式会报 Missing class 直接失败。
# 这三个包不需要，故统一豁免；chinese 是真实依赖，不能豁免。
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# ---------------------------------------------------------------------------
# ML Kit 通用保留规则
# ---------------------------------------------------------------------------
# ML Kit 通过反射加载模型与组件，类名/方法名混淆会导致运行期初始化失败。
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_text** { *; }
-dontwarn com.google.mlkit.**
