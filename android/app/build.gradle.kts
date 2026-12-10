// 必须显式 import：Kotlin DSL 里 `java` 会被解析成 Project 的 java 扩展，
// 写 `java.util.Properties()` 报 Unresolved reference 'util'（CI 实测踩过）。
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.cytest.cytest"
    compileSdk = 37  // 本机 SDK 已有 37，避免额外下载 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.cytest.cytest"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 29  // WebView 代理覆盖需要 API 29+
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        jniLibs {
            // 必须解压到 nativeLibraryDir，否则无法作为独立进程执行
            useLegacyPackaging = true
        }
    }

    signingConfigs {
        create("release") {
            // 固定签名：本地与 CI 必须一致，否则覆盖安装会报「与已安装应用签名不同」
            // 个人项目，keystore 随仓库分发；若将来公开分发请改用 secrets 注入
            //
            // key.properties 存在时优先读它 —— 这是签名轮换的落点：
            // `tool/rotate-keystore.sh finalize` 会把 jks 移出版本控制、把新口令
            // 写进 android/key.properties（该文件已被 android/.gitignore 覆盖）。
            // 如果这里不读它，finalize 之后 release 构建会在**配置阶段**报
            // 「keystore not found」—— 那是构建直接失败，但看起来像签名错误。
            //
            // 没有 key.properties 时回落到仓库内 jks + 旧口令：这样「用旧 key
            // 签最后一批通知版」那一步仍然跑得通（轮换前必须先发那一版）。
            val keyPropsFile = rootProject.file("key.properties")
            if (keyPropsFile.exists()) {
                val props = Properties()
                // 显式标注 it 的类型：Properties.load 有 InputStream / Reader 两个
                // 重载，让编译器自己推会报 "Cannot infer type for type parameter R"。
                keyPropsFile.inputStream().use { input: java.io.InputStream ->
                    props.load(input)
                }
                storeFile = file(props.getProperty("storeFile") ?: "cytest-release.jks")
                storePassword = props.getProperty("storePassword")
                keyAlias = props.getProperty("keyAlias") ?: "cytest"
                keyPassword = props.getProperty("keyPassword")
            } else {
                // ⚠️ 这条回落看着像 fail-open，但它不是：CI 的 `Signing assertion`
                // 把证书 SHA-256 钉成了常量（.github/workflows/build.yml），
                // 回落产出的包会被那道断言拦下。**两者必须同时存在** ——
                // 删回落 → 旧 key 的「通知版」发不出来；删断言 → 回落就真成了
                // 「换把 key 也能过」。别把其中任何一半当冗余删掉。
                storeFile = file("cytest-release.jks")
                storePassword = "cytest123"
                keyAlias = "cytest"
                keyPassword = "cytest123"
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // 直接用 androidx.webkit 的 ProxyController / WebViewFeature 给 WebView 内核设代理
    // （Censys 抓取必须让 WebView 走 Xray 的本地端口）。
    // 插件的 build.gradle 里有这个依赖，但那是它自己的 compileClasspath，
    // 不会暴露给 app 模块 —— 所以这里必须显式声明。
    implementation("androidx.webkit:webkit:1.12.0")
}
