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

        ndk {
            // 只出 arm64。理由不是"省体积"，而是**包里出现了它不支持的 ABI 目录**：
            // 依赖链里 datastore 的预编译桩会按 abi 各带一份
            // （libdatastore_shared_counter.so，armeabi-v7a 4.4K / x86_64 6.2K），
            // 于是 `unzip -Z1 | grep lib/` 会同时看到三个 ABI 目录 ——
            // 而 libflutter.so / libapp.so / libxray.so / libpipeline.so 只有 arm64，
            // 纯 32 位设备照样装不上（INSTALL_FAILED_NO_MATCHING_ABIS）。
            // 这种"看起来支持、实际不支持"的包结构会误导排查，也会让上架工具
            // 误报「含 32 位」。这里把话说死：只有 arm64-v8a。
            abiFilters += "arm64-v8a"
        }
    }

    packaging {
        jniLibs {
            // 必须解压到 nativeLibraryDir，否则无法作为独立进程执行
            useLegacyPackaging = true
            // 只保留 arm64。`defaultConfig.ndk.abiFilters` 对**依赖 AAR 里带的
            // 预编译桩**不生效（实测：加了 abiFilters 之后包内仍有
            // armeabi-v7a / x86_64 的 libdatastore_shared_counter.so），
            // 所以这里再按路径显式排一次。
            //
            // 为什么要排：那两个目录里只有一个 4~6KB 的桩，没有 libflutter.so /
            // libapp.so / libxray.so —— 纯 32 位设备根本装不上，但包结构看起来
            // "支持 32 位"，会让排查和上架扫描误判。ABI 支持与否必须一目了然。
            excludes += setOf("lib/armeabi-v7a/**", "lib/x86_64/**")
        }
    }

    signingConfigs {
        create("release") {
            // 签名材料只在 android/key.properties 里（该文件被 .gitignore 覆盖，
            // 仓库里既没有 jks 也没有口令）：
            //   · 本地：tool/rotate-keystore.sh 生成 / dist/keystore 里有一份
            //   · CI：Materialize keystore 一步从 ANDROID_KEYSTORE_BUNDLE 还原
            //
            // **不做回落**：轮换前这里有一条「读不到就回落仓库内 jks + 旧口令」的
            // 分支，轮换完成后仓库里已经没有 jks 了，回落只会变成两种坏结果之一
            // ——要么构建在配置阶段莫名报 keystore not found，要么悄悄用了别的
            // 签名（然后被 CI 的 Signing assertion 拦下，白烧一轮）。直接 fail-loud。
            val keyPropsFile = rootProject.file("key.properties")
            if (!keyPropsFile.exists()) {
                error(
                    "缺少 android/key.properties：CI 由 ANDROID_KEYSTORE_BUNDLE secret 还原，" +
                        "本地请跑 `bash tool/rotate-keystore.sh status` 确认，或从 dist/keystore 拷一份",
                )
            }
            val props = Properties()
            // 显式标注 lambda 参数类型：Properties.load 有 InputStream / Reader
            // 两个重载，让编译器自己推会报 "Cannot infer type for type parameter R"。
            keyPropsFile.inputStream().use { input: java.io.InputStream ->
                props.load(input)
            }
            val declared = props.getProperty("storeFile") ?: "cytest-release.jks"
            // storeFile 的相对基准有三套可能，必须都试：
            //   · app 模块  → android/app/  (file())
            //   · android 模块 → android/   (rootProject.file())
            //   · 仓库根     → 项目根        (rootProject.parentFile)
            // 脚本与 CI 的 key.properties 里写的是**仓库相对**路径
            // （android/app/cytest-release.jks），直接用 `file()` 会拼成
            // android/app/android/app/… 而报「keystore 不存在」——本地实测踩过。
            val candidates = listOfNotNull(
                file(declared),
                rootProject.file(declared),
                if (declared.startsWith("android/")) {
                    rootProject.file(declared.removePrefix("android/"))
                } else {
                    null
                },
                // Project 没有 parentFile；仓库根 = android 模块目录的父目录
                rootProject.projectDir.parentFile?.resolve(declared),
            )
            storeFile = candidates.firstOrNull { it.exists() }
                ?: error(
                    "keystore 不存在：key.properties 里 storeFile=$declared，" +
                        "已试过 app 模块 / android 模块 / 仓库根三种基准",
                )
            storePassword = props.getProperty("storePassword")
            keyAlias = props.getProperty("keyAlias") ?: "cytest"
            keyPassword = props.getProperty("keyPassword")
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
