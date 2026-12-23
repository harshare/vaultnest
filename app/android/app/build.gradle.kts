plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.vault"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.vault"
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

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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

// Comes along with the billing library, which never uses it.
configurations.configureEach {
    exclude(group = "com.google.android.gms", module = "play-services-location")
}

dependencies {
    // BiometricPrompt + CryptoObject for the Keystore-bound platform key.
    // 1.4.0 needs compileSdk 36.1, which the vendored cargokit plugin can't
    // parse yet; 1.1.0 has the same BiometricPrompt API used here.
    implementation("androidx.biometric:biometric:1.1.0")

    // Encrypted backup: background uploads, and permission for the app's own
    // Google Drive folder. The Drive API itself is called over plain HTTPS.
    implementation("androidx.work:work-runtime:2.12.0")
    implementation("com.google.android.gms:play-services-auth:22.0.0")

    // Selling Pro. It talks to the Play Store app, not to a server of its own.
    // Its usage reports are cut off in AndroidManifest.xml.
    implementation("com.android.billingclient:billing:9.2.1")

    testImplementation("junit:junit:4.13.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    // Android's own org.json is only a stub in JVM tests.
    testImplementation("org.json:json:20261213")

    // The in-vault camera. "strictly" because VaultMuxer.kt uses a part of
    // camera-video that isn't public API: check that class before raising it.
    val camerax = "1.7.0"
    for (part in listOf("core", "camera2", "lifecycle", "video")) {
        implementation("androidx.camera:camera-$part") { version { strictly(camerax) } }
    }
}
