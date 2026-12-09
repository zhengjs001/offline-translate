// SDK 的 Android 侧构建脚本。
//
// 与宿主工程 `android/settings.gradle.kts` 的关系：宿主只声明了
// `com.android.application` / `org.jetbrains.kotlin.android` 两个插件 id，
// **没有**声明 `com.android.library`，所以库模块不能写 `plugins { id(...) }`
// 靠宿主解析，必须自带 buildscript classpath（Flutter 官方插件如
// record_android 就是这个写法）。版本与宿主对齐（AGP 9.1.0 / Kotlin 2.4.0），
// 避免 Gradle 把它升到别的版本。
//
// repositories 只用阿里云镜像：宿主根 build.gradle.kts 明确把
// google() / mavenCentral() 注释掉了，因为本机直连会挂在 socket 读上
// （实测 20~30 分钟无输出）。这里若写直连源，等于把坑重新引进来。
group = "com.kunjingai.offlinetranslate"
version = "1.0.0"

buildscript {
    val kotlinVersion = "2.4.0"
    repositories {
        maven("https://maven.aliyun.com/repository/google")
        maven("https://maven.aliyun.com/repository/public")
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.1.0")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        maven("https://maven.aliyun.com/repository/google")
        maven("https://maven.aliyun.com/repository/public")
    }
}

plugins {
    id("com.android.library")
}

android {
    // 与宿主 App 的 applicationId 无关，是 SDK 自己的 Android 包名。
    // 通道实现类、两个前台服务都在这个包下。
    namespace = "com.kunjingai.offlinetranslate.plugin"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        minSdk = 24

        // R8 规则必须随 AAR 下发：宿主 App 一开 minifyEnabled，原生库按类名/方法名
        // 反射的那部分会被裁掉 —— 而且**只在 release 崩**，debug 和单测全正常。
        // 踩过两次（sherpa 的 OfflineTtsModelConfig 被裁 → SIGABRT 闪退）。
        // 规则正文放 consumer-rules.pro，宿主不需要抄任何配置。
        consumerProguardFiles("consumer-rules.pro")
    }
}

dependencies {
    // google_mlkit_text_recognition 把各语种识别器声明为 compileOnly，
    // 用到哪种脚本必须由集成方显式引入，否则 R8 报 Missing class、运行期
    // NoClassDefFoundError。
    //
    // 五个脚本全引：拉丁由 text-recognition（上面插件的 implementation）自带，
    // 中/日/韩/天城各一个 AAR。日韩**不能**复用中文识别器——它们是独立的
    // 模型与独立的 options 类，只引 chinese 会在选日韩时直接崩。
    //
    // 代价：每个 AAR 约 +3 MB（内含 tflite 模型），四个共约 +12 MB APK。
    // 版本必须与插件的 compileOnly 声明一致（16.0.1），否则二进制不兼容。
    implementation("com.google.mlkit:text-recognition-chinese:16.0.1")
    implementation("com.google.mlkit:text-recognition-japanese:16.0.1")
    implementation("com.google.mlkit:text-recognition-korean:16.0.1")
    implementation("com.google.mlkit:text-recognition-devanagari:16.0.1")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}
