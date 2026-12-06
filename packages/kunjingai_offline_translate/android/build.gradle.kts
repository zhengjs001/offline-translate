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
    // 用到哪种脚本必须由集成方显式引入，否则 R8 报 Missing class、运行期 ClassNotFound。
    // OCR 只走中文脚本（含日/韩共用中文识别器），故只引 chinese。
    implementation("com.google.mlkit:text-recognition-chinese:16.0.1")

    // MeloTTS 走 sherpa-onnx 官方 Android 运行时，用的是
    // `sherpa-onnx-static-link-onnxruntime` 那个产物的**拆包**：
    //   libs/sherpa-onnx.jar                          ← AAR 里的 classes.jar
    //   src/main/jniLibs/<abi>/libsherpa-onnx-jni.so  ← AAR 里的 jni
    // 为什么不直接 implementation 一个 .aar：Kotlin DSL 不支持 Groovy 的
    // name/ext 映射写法，flatDir 的坐标写法在 AGP 9 上又不保证可用；
    // 拆成 jar + jniLibs 是任何版本都认的形式。
    //
    // 为什么必须是 static-link 版本：普通版 AAR 的 arm64 里带一份
    // libonnxruntime.so，和 flutter_onnxruntime（Supertonic 用）同名，
    // 打包阶段直接报 "2 files found with path lib/arm64-v8a/libonnxruntime.so"。
    implementation(files("libs/sherpa-onnx.jar"))
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}
