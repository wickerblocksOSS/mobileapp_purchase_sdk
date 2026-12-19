plugins {
    id("com.android.library")
}

group = "dev.storepurchases.android"
version = "1.0.0-dev.58"

android {
    externalNativeBuild { cmake { path = file("src/main/cpp/CMakeLists.txt") } }
    namespace = "dev.storepurchases.android"
    compileSdk = 36
    defaultConfig {
        minSdk = 24
        consumerProguardFiles("src/main/cpp/consumer-rules.pro")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    implementation("com.android.billingclient:billing:9.1.0")
    implementation("androidx.work:work-runtime:2.10.5")
}
