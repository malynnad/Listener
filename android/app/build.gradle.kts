import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 发布签名从 android/key.properties 读取（该文件已在 .gitignore 中，不会进仓库）。
// 文件缺失时回退到 debug 签名，保证 clone 下来即可构建、可直接 `flutter run --release`。
val keystoreProperties = Properties().apply {
    val f = rootProject.file("key.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
val hasReleaseKey = keystoreProperties.getProperty("storeFile") != null

android {
    namespace = "com.listener.player"
    // permission_handler_android 要求依赖方以 37 及以上编译，
    // 这里显式指定，而不是跟随 flutter.compileSdkVersion（36）。
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.listener.player"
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

    // 只保留 arm64 的原生库。media_kit_libs_android_audio 会把各 ABI 的
    // libmpv.so 一起带进 APK，而 --target-platform 只约束 Dart AOT，
    // 管不到第三方 so；不过滤的话会多出约 13 MB 用不上的副本。
    //
    // defaultConfig.ndk.abiFilters 对从 AAR 带进来的 jniLibs 实测不生效，
    // 必须在最终打包阶段按路径排除。
    //
    // 这是一条可随时撤销的打包过滤，仓库里并不存这些二进制文件：
    // 删掉本段重新构建，其它架构就会回来，so 由 pub 依赖在构建期
    // 从 GitHub Releases 重新下载。
    packaging {
        jniLibs {
            excludes += setOf(
                "**/armeabi-v7a/**",
                "lib/armeabi-v7a/**",
                "**/x86/**",
                "lib/x86/**",
                "**/x86_64/**",
                "lib/x86_64/**",
            )
        }
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKey) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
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
