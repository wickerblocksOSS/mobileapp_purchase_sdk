pluginManagement {
    plugins { id("com.android.library") version "9.2.1" }
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositories { google(); mavenCentral() }
}
rootProject.name = "mobileapp_purchase_sdk_android"
