import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keyFile = rootProject.file("key.properties")
val releaseSigning = Properties()
if (keyFile.isFile) {
    keyFile.inputStream().use { releaseSigning.load(it) }
    listOf("storeFile", "storePassword", "keyAlias", "keyPassword").forEach { name ->
        require(!releaseSigning.getProperty(name).isNullOrBlank()) {
            "Missing release signing setting: $name"
        }
    }
}

android {
    namespace = "org.aidescribesworld.ai_describes_world"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Change this application ID before publishing to a store.
        applicationId = "org.aidescribesworld.ai_describes_world"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keyFile.isFile) {
            create("worldlensRelease") {
                storeFile = rootProject.file(releaseSigning.getProperty("storeFile"))
                storePassword = releaseSigning.getProperty("storePassword")
                keyAlias = releaseSigning.getProperty("keyAlias")
                keyPassword = releaseSigning.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            if (keyFile.isFile) {
                signingConfig = signingConfigs.getByName("worldlensRelease")
            }
            // Never distribute an unsigned or debug-signed APK as a release.
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    implementation("com.google.ar:core:1.48.0")
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.23.2")
    implementation("io.github.webrtc-sdk:android:150.7871.01")
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
