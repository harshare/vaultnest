import java.util.Properties
import org.gradle.api.artifacts.component.ModuleComponentIdentifier

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The upload key, for the release's author only. docs/release/checklist.md says
// how to make it. Never commit it, or this file.
val uploadKey = rootProject.file("key.properties").takeIf { it.exists() }?.let { file ->
    Properties().apply { file.inputStream().use { load(it) } }
}

android {
    // The code's package, which Rust and the R8 rules name. Users never see it.
    namespace = "com.example.vault"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Can never change once the app is published. Google Drive backup is
        // set up for this id and the signing key.
        applicationId = "io.github.harshare.vaultnest"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Both from pubspec.yaml: `version: <name>+<code>`. Google Play refuses
        // a code that isn't higher than the last one.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (uploadKey != null) {
            create("upload") {
                storeFile = rootProject.file(uploadKey.getProperty("storeFile"))
                storePassword = uploadKey.getProperty("storePassword")
                keyAlias = uploadKey.getProperty("keyAlias")
                keyPassword = uploadKey.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Flutter's plugin adds its own rules and proguard-rules.pro.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles("crash-reports.pro")
            ndk { debugSymbolLevel = "SYMBOL_TABLE" }
            // Without the upload key, `flutter run --release` still works. Such
            // a build can't be made into a bundle for Google Play: see below.
            signingConfig = signingConfigs.getByName(if (uploadKey != null) "upload" else "debug")
        }
    }
}

// What goes to Google Play is always a bundle. Better no bundle than a wrong one.
gradle.taskGraph.whenReady {
    if (hasTask(":app:bundleRelease")) {
        val problems = listOfNotNull(
            "android/key.properties is missing, so it would be signed with the debug key"
                .takeIf { uploadKey == null },
            "it isn't obfuscated: use app/tool/release.sh"
                .takeIf { findProperty("dart-obfuscation") != "true" },
        )
        if (problems.isNotEmpty()) {
            throw GradleException("No release bundle: ${problems.joinToString("; ")}.")
        }
    }
}

// For tool/licences.dart: the libraries in the release build, and their files.
tasks.register("releaseLibraries") {
    val classpath = configurations.named("releaseRuntimeClasspath")
    doLast {
        val downloaded = classpath.get().incoming.artifactView {
            componentFilter { it is ModuleComponentIdentifier }
        }
        for (artifact in downloaded.artifacts) {
            val id = artifact.id.componentIdentifier as ModuleComponentIdentifier
            println("library ${id.moduleIdentifier} ${artifact.file}")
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
