pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        // 本地仓库优先：极少数旧 artifact（如 kotlin-compiler-embeddable 1.7.10）
        // 在这台机器上无论走哪个源都会挂住，手工 curl 放进 ~/.m2 后从这里取。
        mavenLocal()
        // 国内直连 dl.google.com / Maven Central 会逐个超时：clean 之后要重新
        // 解析全部依赖，实测卡十几分钟毫无输出（daemon 日志停在 build 开始，
        // build 目录零写入）。阿里云镜像代理了这三个源，放在前面优先命中。
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        // 直连源全部去掉：Gradle 会记住 artifact 的原始仓库，一旦落到
        // gradlePluginPortal（Cloudflare）上，就会挂在下 jar 的 socket 读上不动，
        // daemon 日志停在 Executing build、build 目录零写入（实测 20~30 分钟）。
        // 阿里云这三个镜像已代理 google / central / plugin-portal，实测该 jar 200。
        // google()
        // mavenCentral()
        // gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.1.0" apply false
    id("org.jetbrains.kotlin.android") version "2.4.0" apply false
}

include(":app")
