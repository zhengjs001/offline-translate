import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 正式签名配置放在 android/key.properties，密钥库本体在 D:/AI/project/marketToken/app-keystore/upload-keystore.jks
// （凭证统一收在 marketToken，不在工程目录内；storeFile 写绝对路径）。
// 文件缺失时回退 debug 签名，保证新环境仍能出包 —— 注意这会出**未签名正式包**，发布前务必确认 key.properties 存在。
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}

android {
    namespace = "com.kunjing.yileme"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.kunjing.yileme"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            // 有 key.properties 时用正式签名，否则回退 debug（仅本地冒烟）。
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    // .so 默认按 STORED（不压缩）打进 APK，因为这样安装时不用解压、启动更快。
    // 但这个包里有几个大家伙（libonnxruntime 27.3 MB、libtranslate_jni 15.6 MB、
    // libflutter 11.2 MB、libmlkit_ocr 10.6 MB；历史上还有 libsherpa-onnx-jni
    // 23.8 MB，随 MeloTTS 删除后已不在包里），全不压缩曾把 arm64 包顶到 104.5 MB
    // —— 正好越过蒲公英免费版 100 MB 单文件上限，
    // 上传直接被判 code=203 invalid file（v7a 的 77 MB 包能传，才定位到是体积）。
    // 改成压缩打包，安装时由系统解压到 lib/ 目录，dlopen 行为完全一致，
    // 只是 APK 小一半、安装多花几秒、占用存储不变。
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

dependencies {
    // 这里**故意什么都不加**。
    //
    // 原来这两条（sherpa-onnx.jar 与 text-recognition-chinese）是「App 侧显式
    // 引入」，现在整个原生层和 OCR 依赖都随 kunjingai_offline_translate 的 AAR
    // 下发，由那个包的 build.gradle.kts 声明。宿主这边再写一遍等于把「SDK 是否
    // 自足」这个事实盖住 —— 客户少配一条就崩，我们却测不出来。
    //
    // 所以：宿主保持空依赖，让本工程的每一次构建都在替客户验证「零配置集成」。
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
