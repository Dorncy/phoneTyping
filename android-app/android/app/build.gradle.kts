import org.gradle.api.GradleException
import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val requireReleaseSigning =
    System.getenv("REQUIRE_RELEASE_SIGNING")?.trim().equals("true", ignoreCase = true)

val envStoreFile = System.getenv("ANDROID_STORE_FILE")?.trim().orEmpty()
val envStorePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")?.trim().orEmpty()
val envKeyAlias = System.getenv("ANDROID_KEY_ALIAS")?.trim().orEmpty()
val envKeyPassword = System.getenv("ANDROID_KEY_PASSWORD")?.trim().orEmpty()
val hasAnyEnvSigning = envStoreFile.isNotEmpty() ||
    envStorePassword.isNotEmpty() ||
    envKeyAlias.isNotEmpty() ||
    envKeyPassword.isNotEmpty()

val keystorePropertiesFile = rootProject.file("key.properties")
val hasKeyProperties = keystorePropertiesFile.exists()

var releaseStoreFile: File? = null
var releaseStorePassword = ""
var releaseKeyAlias = ""
var releaseKeyPassword = ""
var hasValidReleaseSigning = false

fun resolveKeystoreFile(storeFilePath: String): File {
    val rawFile = File(storeFilePath)
    if (rawFile.isAbsolute) {
        return rawFile
    }
    val fromRoot = rootProject.file(storeFilePath)
    if (fromRoot.exists() && fromRoot.isFile) {
        return fromRoot
    }
    return project.file(storeFilePath)
}

if (hasAnyEnvSigning) {
    if (envStoreFile.isEmpty() ||
        envStorePassword.isEmpty() ||
        envKeyAlias.isEmpty() ||
        envKeyPassword.isEmpty()
    ) {
        throw GradleException(
            "Invalid release signing configuration: incomplete CI signing environment variables " +
                "(ANDROID_STORE_FILE, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, ANDROID_KEY_PASSWORD are all required)."
        )
    }
    val candidate = resolveKeystoreFile(envStoreFile)
    if (!candidate.exists() || !candidate.isFile) {
        throw GradleException(
            "Invalid release signing configuration: CI keystore file does not exist at '${candidate.path}'."
        )
    }
    releaseStoreFile = candidate
    releaseStorePassword = envStorePassword
    releaseKeyAlias = envKeyAlias
    releaseKeyPassword = envKeyPassword
    hasValidReleaseSigning = true
} else if (hasKeyProperties) {
    if (!keystorePropertiesFile.isFile) {
        throw GradleException(
            "Invalid release signing configuration: '${keystorePropertiesFile.path}' exists but is not a regular file."
        )
    }
    val keystoreProperties = Properties()
    keystorePropertiesFile.inputStream().use { stream ->
        keystoreProperties.load(stream)
    }
    val storeFilePath = keystoreProperties.getProperty("storeFile")?.trim().orEmpty()
    val storePasswordValue = keystoreProperties.getProperty("storePassword")?.trim().orEmpty()
    val keyAliasValue = keystoreProperties.getProperty("keyAlias")?.trim().orEmpty()
    val keyPasswordValue = keystoreProperties.getProperty("keyPassword")?.trim().orEmpty()

    if (storeFilePath.isEmpty() ||
        storePasswordValue.isEmpty() ||
        keyAliasValue.isEmpty() ||
        keyPasswordValue.isEmpty()
    ) {
        throw GradleException(
            "Invalid release signing configuration: android/key.properties is missing one or more required keys " +
                "(storeFile, storePassword, keyAlias, keyPassword)."
        )
    }
    val candidate = resolveKeystoreFile(storeFilePath)
    if (!candidate.exists() || !candidate.isFile) {
        throw GradleException(
            "Invalid release signing configuration: keystore file listed in key.properties was not found at '${candidate.path}'."
        )
    }
    releaseStoreFile = candidate
    releaseStorePassword = storePasswordValue
    releaseKeyAlias = keyAliasValue
    releaseKeyPassword = keyPasswordValue
    hasValidReleaseSigning = true
} else if (requireReleaseSigning) {
    throw GradleException(
        "Invalid release signing configuration: REQUIRE_RELEASE_SIGNING=true, but neither CI signing environment variables nor android/key.properties were found."
    )
}

android {
    namespace = "com.phonetyping.phone_typing"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.phonetyping.phone_typing"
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
        if (hasValidReleaseSigning) {
            create("release") {
                storeFile = releaseStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            // Fall back to debug signing only when no release signing config or REQUIRE_RELEASE_SIGNING is requested.
            signingConfig = if (hasValidReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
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
