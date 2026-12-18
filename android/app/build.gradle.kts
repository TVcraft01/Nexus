import java.io.FileInputStream
import java.util.Properties
import org.gradle.api.tasks.Exec

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: one key of the owner's own, kept OUT of this repository.
//
// This block used to hold the keystore and both passwords in plain text, in a
// public repo. A signing key is the one thing that decides whether Android
// accepts an APK as a Nexus update: with the file and its password, anyone
// could sign an app the phone installs over this one. That key was deleted and
// must be treated as dead.
//
// So the credentials now come from android/key.properties, which is in
// .gitignore and therefore never in the checkout. The README section "The
// Android signing key" has the one keytool command that makes the key and the
// four lines this file reads. No password belongs in a file git can see.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}
val hasReleaseKey =
    keystorePropertiesFile.exists() &&
        !keystoreProperties.getProperty("storeFile").isNullOrBlank() &&
        !keystoreProperties.getProperty("storePassword").isNullOrBlank()

// One sentence, no trace, no guesswork: this is all a release build says when
// there is no key to sign with. Debug builds never read it.
val noReleaseKey =
    "The release signing key is not set up: android/key.properties is missing or " +
        "empty. Follow 'The Android signing key' in README.md: one keytool command " +
        "makes the key, then that file gives its path and passwords."

android {
    namespace = "dev.nexus.nexus"
    compileSdk = flutter.compileSdkVersion
    // iroh_flutter builds its Rust crate with NDK 29 for 16 KB page alignment.
    ndkVersion = "29.0.14206865"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.nexus.nexus"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            // Only read from the file, never from this script.
            if (hasReleaseKey) {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Set only when there is a key. Without one the release stays
            // unsigned, and the check below fails the build with one sentence
            // instead of letting an unsigned APK out quietly.
            if (hasReleaseKey) {
                signingConfig = signingConfigs.getByName("release")
            }
            // The default Flutter release rules, plus the project's own: R8
            // fails the build on ML Kit's references to text-recognizer
            // scripts this app never asks for — see proguard-rules.pro. The
            // rule is unchanged now that ML Kit is called from VisionBridge.kt
            // rather than through a Dart package; the artifact is the same.
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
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

// Real Llama split helper: build it for Android when the jniLibs are missing.
// The build script fetches the pinned llama.cpp commit and needs NDK 29.
val nexusRepoRoot = rootProject.projectDir.parentFile
val splitEngineJni = file("src/main/jniLibs")
val buildSplitEngine = tasks.register<Exec>("buildSplitEngine") {
    workingDir = nexusRepoRoot
    commandLine("bash", "tool/build_split_engine.sh", "android")
    onlyIf {
        !File(splitEngineJni, "arm64-v8a/libnexus_split.so").exists() ||
            !File(splitEngineJni, "x86_64/libnexus_split.so").exists()
    }
}
tasks.named("preBuild") {
    dependsOn(buildSplitEngine)
}

// The failure itself: raised at execution time, only when a release build is
// actually asked for. A debug build configures this same script and must keep
// working with no key at all, so the check cannot sit in the android { } block.
gradle.taskGraph.whenReady {
    val askedForRelease = allTasks.any { task ->
        task.name == "packageRelease" ||
            task.name == "assembleRelease" ||
            task.name == "bundleRelease"
    }
    if (askedForRelease && !hasReleaseKey) {
        throw GradleException(noReleaseKey)
    }
}

dependencies {
    // On-device vision, called directly from VisionBridge.kt. These are the
    // exact artifacts and versions the google_mlkit_* Dart packages pinned, so
    // the phone's OCR and labeling behaviour does not change; the packages
    // themselves are gone because they required iOS 15.5 and the iOS build now
    // targets 15.0 for an iPhone 6s.
    //
    // `text-recognition` bundles the Latin model only, which is the one this
    // app has always asked for. The other scripts stay out of the APK.
    implementation("com.google.mlkit:text-recognition:16.0.1")
    implementation("com.google.mlkit:image-labeling:17.0.9")

    // USB serial for ESP32/Arduino boards plugged into the phone (USB-OTG).
    implementation("com.github.mik3y:usb-serial-for-android:3.7.0")

    // JVM unit tests (e.g. the contact-name matching logic in MainActivity).
    testImplementation("junit:junit:4.13.2")
}
