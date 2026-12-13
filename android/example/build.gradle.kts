import groovy.json.JsonSlurper
import java.util.Properties

plugins {
    id("com.android.application")
}

// Notifications need the app registered in Firebase: put its google-services.json next to this file (ignored by git).
// The app then takes the package name registered there, so any registered Android app of yours works.
val firebase = file("google-services.json")
val firebasePackage: String? = if (firebase.exists()) {
    @Suppress("UNCHECKED_CAST")
    val clients = (JsonSlurper().parse(firebase) as Map<String, Any?>)["client"] as List<Map<String, Any?>>
    @Suppress("UNCHECKED_CAST")
    ((clients.first()["client_info"] as Map<String, Any?>)["android_client_info"] as Map<String, Any?>)["package_name"] as String
} else {
    null
}
if (firebasePackage != null) apply(plugin = "com.google.gms.google-services")

// The key stays out of the repository: observa.key=pk_… in android/local.properties (ignored by git).
val local = Properties().apply {
    rootProject.file("local.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
}

android {
    namespace = "com.integralways.observa.android.example"
    compileSdk = 35

    defaultConfig {
        applicationId = firebasePackage ?: "com.integralways.observa.android.example"
        minSdk = 23
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
        buildConfigField("boolean", "FIREBASE", (firebasePackage != null).toString())
        buildConfigField("String", "OBSERVA_KEY", "\"${local.getProperty("observa.key", "")}\"")
        // The emulator reaches the computer's localhost at 10.0.2.2.
        buildConfigField("String", "OBSERVA_ENDPOINT",
            "\"${local.getProperty("observa.endpoint", "http://10.0.2.2:8090")}\"")
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
    }
}

dependencies {
    implementation(project(":observa-android"))
    // Without google-services.json Firebase stays off, and the example never calls it.
    implementation("com.google.firebase:firebase-messaging:25.0.1")
}
