plugins {
    id("com.android.library")
}

group = "com.andresmontano.native_haptics_and_audio"
version = "1.0-SNAPSHOT"

// Built-in Kotlin. AGP 9 either compiles Kotlin itself (android.builtInKotlin,
// on by default) or has KGP applied by Flutter's Gradle plugin; declaring KGP
// here would be a hard error. AGP 8 has neither, and Flutter's auto-apply only
// landed in 3.44, so on that path we apply it ourselves.
//
// Kept as an imperative apply rather than a `plugins {}` entry on purpose:
// Flutter scans plugin build scripts for a `plugins { id("kotlin-android") }`
// block and warns consumers by name about plugins that still declare KGP. This
// form is invisible to that scan.
val agpMajor: Int =
    com.android.Version.ANDROID_GRADLE_PLUGIN_VERSION
        .substringBefore('.')
        .toInt()

if (agpMajor < 9) {
    apply(plugin = "org.jetbrains.kotlin.android")
}

android {
    namespace = "com.andresmontano.native_haptics_and_audio"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        minSdk = 24
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            isReturnDefaultValues = true
            all {
                it.useJUnitPlatform()

                it.outputs.upToDateWhen { false }

                it.testLogging {
                    events("passed", "skipped", "failed", "standardOut", "standardError")
                    showStandardStreams = true
                }
            }
        }
    }
}

// Replaces `android { kotlinOptions { jvmTarget } }`, which KGP deprecated and
// AGP 9 no longer exposes. Reached through the extension rather than a `kotlin {}`
// block because KGP is absent from this script's plugins block, so Gradle
// generates no type-safe accessor for it.
extensions.configure(
    org.jetbrains.kotlin.gradle.dsl.KotlinAndroidProjectExtension::class.java,
) {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlin:kotlin-test")
    testImplementation("org.mockito:mockito-core:5.0.0")
    // The suite is JUnit 4 but testOptions runs on the JUnit Platform; without
    // the vintage engine the platform discovers nothing and the task passes
    // with zero tests.
    testRuntimeOnly("org.junit.vintage:junit-vintage-engine:5.10.2")
}
