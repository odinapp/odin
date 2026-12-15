import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}
val requiredKeystoreKeys = listOf("storePassword", "keyPassword", "keyAlias", "storeFile")
val missingKeystoreKeys = requiredKeystoreKeys.filter { keystoreProperties.getProperty(it).isNullOrBlank() }
val keystoreStoreFile = keystoreProperties.getProperty("storeFile")?.trim()?.takeIf { it.isNotEmpty() }?.let { rootProject.file(it) }

android {
    namespace = "com.odin.odin"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.odin.odin"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists() && missingKeystoreKeys.isEmpty()) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias").trim()
                keyPassword = keystoreProperties.getProperty("keyPassword").trim()
                storeFile = keystoreStoreFile
                storePassword = keystoreProperties.getProperty("storePassword").trim()
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release")
        }
    }
}

flutter {
    source = "../.."
}

val releaseArtifactTaskPatterns = listOf(
    Regex("^(assemble|bundle|install|package|sign|publish|validateSigning).*Release$"),
    Regex("^(package|sign|publish).*Release(Bundle|Apk|UniversalApk)$"),
    Regex("^(makeApkFromBundle|extractApks|extractApksFromBundle|zipApks)For.*Release$"),
)

gradle.taskGraph.whenReady {
    if (allTasks.any { task -> task.project == project && releaseArtifactTaskPatterns.any { it.matches(task.name) } }) {
        if (!keystorePropertiesFile.exists()) {
            throw GradleException("android/key.properties is missing. Release builds must be signed with the upload key.")
        }
        if (missingKeystoreKeys.isNotEmpty()) {
            throw GradleException("android/key.properties is missing required properties: ${missingKeystoreKeys.joinToString(", ")}.")
        }
        if (keystoreStoreFile == null || !keystoreStoreFile.exists()) {
            throw GradleException("Keystore file not found: ${keystoreStoreFile?.path ?: "<unset>"} (from android/key.properties storeFile).")
        }
    }
}
