plugins {
    id("org.jetbrains.kotlin.multiplatform")
    // AGP's KMP library plugin (OPEN-WORK G4, 2026-09-13): KGP 2.4 deprecates
    // org.jetbrains.kotlin.multiplatform + com.android.library in one project,
    // and AGP 9's new DSL does not support that pairing at all. The Android
    // target is configured in kotlin { android { } } below (KGP 2.4 deprecates the
    // older `androidLibrary { }` spelling of the same block); there is no
    // android { } block any more.
    id("com.android.kotlin.multiplatform.library")
    id("org.jetbrains.kotlin.plugin.serialization")
}

kotlin {
    // ── Android target ───────────────────────────────────────────
    android {
        namespace = "app.birdo.vpn.shared"
        compileSdk = 35
        minSdk = 29
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
        // commonTest (FlagUtils/FormatUtils/InputValidator) runs on the JVM as
        // `:shared:testAndroidHostTest`. The root `testDebugUnitTest` COMPILES
        // this module but runs no test task inside it, so android-ci.yml (and
        // android.yml's release gate) name the host-test task explicitly.
        withHostTestBuilder { }
        lint {
            abortOnError = true
            warningsAsErrors = true
            lintConfig = rootProject.file("lint.xml")
        }
    }

    // ── No Apple targets (MR-2858) ───────────────────────────────
    // Four Apple targets were declared here (iOS device, both iOS simulators,
    // Apple Silicon macOS), each with a static `BirdoShared` framework, and
    // nothing used them: no Swift file imports BirdoShared, the Xcode project
    // does not link it, and no workflow builds it (MR-1085;
    // MobileMiscRowsGuardTest keeps it so). The iOS and macOS apps are Swift.
    // The targets still cost a Kotlin/Native toolchain:
    // gradle/verification-metadata.xml had to list kotlin-native-prebuilt and
    // every library's Apple klibs, and a build on a Mac needed a macos-aarch64
    // prebuilt the file never listed. To add them back, restore the target
    // list and the Apple `actual`s from MR-2858's parent and regenerate the
    // verification metadata (the Kotlin/Native entries return), together with
    // whatever consumes them.

    // Typed source-set accessors (commonMain, commonTest) instead of
    // `val x by getting`: Gradle 9.6 deprecates the delegate form.
    sourceSets {
        commonMain {
            dependencies {
                // Same 1.13.0 as the app module. This sat on 1.9.0 while the root
                // Kotlin pin was 2.2.21: 1.10+/1.11 ship Kotlin/Native klibs with
                // ABI 2.3.0, which the 2.2.x compiler cannot read, so
                // `compileKotlinIosArm64` broke while the JVM/Android path
                // tolerated the skew. With no Apple target (MR-2858) only the
                // Android build reads it; keep it on the app's version.
                implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.13.0")
                implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")
                // No Ktor (MR-2092). It was declared here and imported by
                // nothing, and its Android engine (ktor-client-okhttp) pulled the
                // app's runtime OkHttp past the version app/build.gradle.kts
                // declares. The app talks HTTP through Retrofit/OkHttp; an HTTP
                // client added here must not drag in a second OkHttp
                // (OkHttpVersionAlignmentTest).
            }
        }
        commonTest {
            dependencies {
                implementation(kotlin("test"))
                implementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
            }
        }

        // androidMain needs no block: it comes from Kotlin's default hierarchy
        // template. Wiring source-set edges by hand (`by creating` + dependsOn)
        // made the plugin skip the template and warn on every build.
    }
}
