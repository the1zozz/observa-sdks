plugins {
    id("com.android.library")
    `maven-publish`
}

android {
    namespace = "com.integralways.observa.android"
    compileSdk = 35

    defaultConfig {
        minSdk = 23
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    testOptions {
        unitTests.isReturnDefaultValues = false
    }

    publishing {
        singleVariant("release") {
            withSourcesJar()
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
        explicitApi()
    }
}

dependencies {
    // org.json is part of Android; the unit tests run on the JVM, where only its stubs are.
    testImplementation("org.json:json:20250517")
    testImplementation("junit:junit:4.13.2")
}

publishing {
    publications {
        register<MavenPublication>("release") {
            groupId = "com.github.the1zozz.observa-sdks"
            artifactId = "observa-android"
            version = project.version.toString()
            afterEvaluate { from(components["release"]) }
        }
    }
}
