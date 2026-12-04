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
}

dependencies {
    // google_mlkit_text_recognition 把各语种识别器声明为 compileOnly，
    // 用到哪种脚本就必须由 App 侧显式引入，否则 R8 报 Missing class、运行期 ClassNotFound。
    // 本工程 OCR 走中文脚本（含日/韩共用中文识别器），故只引入 chinese。
    implementation("com.google.mlkit:text-recognition-chinese:16.0.1")

    // MOSS-TTS 原生推理桥直接使用 ORT 的 Java API。flutter_onnxruntime 插件
    // 自己也是 implementation 引入同一个坐标，但 **implementation 依赖不会
    // 暴露给消费方编译期**，所以这里必须显式再声明一次；版本与插件保持一致，
    // Gradle 会去重成一份，不会多打进一个 so。
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.28.0")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
