import java.util.Properties

plugins {
    id("com.android.application")
    kotlin("android")
    kotlin("kapt")
    alias(libs.plugins.kotlin.compose)
    id("com.google.dagger.hilt.android")
    alias(libs.plugins.play.publisher)
}

val keystoreProps = Properties().apply {
    val f = rootProject.file("keystore.properties")
    if (f.exists()) {
        f.inputStream().use(::load)
    }
}

val secretValue: (String) -> String? = { key ->
    System.getenv(key)
        ?: providers.gradleProperty(key).orNull
        ?: keystoreProps.getProperty(key)
}

android {
    namespace = "com.bontecou.syncmd"
    compileSdk = 36
    
    defaultConfig {
        // Setup links for ScrawlKit (debug builds): `scrawl link --scheme syncmdscrawl`.
        manifestPlaceholders["scrawlScheme"] = "syncmdscrawl"
        // The free Play listing: GitSync.md is free to download and sold through a
        // one-time in-app unlock (billing/AppUnlock). The paid md.gitsync.md listing
        // is being retired.
        applicationId = "com.bontecou.syncmd"
        minSdk = 28
        targetSdk = 36
        versionCode = 22
        versionName = "1.1.11"
        // Release CI (.github/workflows/android-play-release.yml) passes the Play version as
        // -Psyncmd.versionCode=<N> -Psyncmd.versionName=<X.Y.Z>; without them the values above apply.
        // Keep versionName above a plain string literal: scripts/check_changelog_versions.py reads it.
        providers.gradleProperty("syncmd.versionCode").orNull?.let { versionCode = it.trim().toInt() }
        providers.gradleProperty("syncmd.versionName").orNull?.let { versionName = it.trim() }

        // Free download, one-time unlock before the first vault (mirrors iOS
        // FeatureFlags.hardPaywallEnabled). False treats every install as unlocked.
        buildConfigField("boolean", "HARD_PAYWALL", "true")

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        vectorDrawables {
            useSupportLibrary = true
        }
    }
    
    val releaseStoreFilePath = secretValue("RELEASE_STORE_FILE")
    val releaseStorePassword = secretValue("RELEASE_STORE_PASSWORD")
    val releaseKeyAlias = secretValue("RELEASE_KEY_ALIAS")
    val releaseKeyPassword = secretValue("RELEASE_KEY_PASSWORD")

    signingConfigs {
        create("release") {
            if (!releaseStoreFilePath.isNullOrBlank()) {
                storeFile = file(releaseStoreFilePath)
            }
            storePassword = releaseStorePassword
            keyAlias = releaseKeyAlias
            keyPassword = releaseKeyPassword
        }
    }

    buildTypes {
        debug {
            applicationIdSuffix = ".debug"
            versionNameSuffix = "-debug"
            // Instrumentation suites start from empty installs; they inject their own
            // AppUnlock when they exercise the paywall. Pass -Psyncmd.hardPaywall=true
            // to try the paywall in a debug build.
            buildConfigField("boolean", "HARD_PAYWALL", (findProperty("syncmd.hardPaywall") ?: "false").toString())
        }
        release {
            if (
                !releaseStoreFilePath.isNullOrBlank() &&
                    !releaseStorePassword.isNullOrBlank() &&
                    !releaseKeyAlias.isNullOrBlank() &&
                    !releaseKeyPassword.isNullOrBlank()
            ) {
                signingConfig = signingConfigs.getByName("release")
            } else {
                logger.warn(
                    "Release signing not configured. Set RELEASE_STORE_FILE, RELEASE_STORE_PASSWORD, RELEASE_KEY_ALIAS, RELEASE_KEY_PASSWORD (env, gradle.properties, or keystore.properties)."
                )
            }

            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
    
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    
    kotlin {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }
    
    lint {
        // Release CI runs :app:lintRelease, so new errors fail it and warnings stay visible. The baseline
        // is empty: its 6 MissingTranslation entries for pending_checkout_strings.xml were removed once
        // those strings were translated (#221). Keep it empty; fix new errors instead of baselining them.
        baseline = file("lint-baseline.xml")
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }
    
    packaging {
        // Google Play requires 16 KB page-size support: keep .so files uncompressed so
        // AGP (8.5.1+) aligns them on 16 KB boundaries inside the APK.
        jniLibs {
            useLegacyPackaging = false
        }
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
            // JGit ships duplicate licence/notice files
            excludes += "META-INF/LICENSE"
            excludes += "META-INF/LICENSE.txt"
            excludes += "META-INF/NOTICE"
            excludes += "META-INF/NOTICE.txt"
            excludes += "META-INF/eclipse.inf"
            excludes += "META-INF/versions/**/OSGI-INF/MANIFEST.MF"
            excludes += "META-INF/DEPENDENCIES"
        }
    }
}

play {
    val configuredPath =
        secretValue("PLAY_CONSOLE_KEY_PATH")
            ?: "${System.getProperty("user.home")}/.config/play-console/play-publisher-crested-drive-492000-u7.json"

    val serviceKeyFile = file(configuredPath)
    if (serviceKeyFile.exists()) {
        serviceAccountCredentials.set(serviceKeyFile)
    } else {
        logger.warn("Play Console key not found at: $configuredPath")
    }

    track.set("internal")
    defaultToAppBundles.set(true)
}

// ─── In-app changelog (What's New) ─────────────────────────────────────────
// The What's New sheet reads android/CHANGELOG.android.md (plus optional CHANGELOG.android.<lang>.md
// and android/changelog-media/) from assets/changelog/ as CHANGELOG.md / CHANGELOG.<lang>.md. The
// files stay where people edit them; this copies them into a generated assets folder at build time.
// Release assets hold only these files; the iOS fixture below is debug-only.
//
// Debug builds also package the iPhone app's Sync.md/CHANGELOG.md and its release-note video
// under assets/changelog-fixtures/ios/ (read only, never moved): `-e syncmd.changelogFixture ios`
// shows that history so Argent QA can exercise the media paths. Release builds never include it.
abstract class ChangelogAssetsTask : DefaultTask() {
    @get:InputFiles @get:PathSensitive(PathSensitivity.RELATIVE) abstract val sources: ConfigurableFileCollection
    @get:Input abstract val folder: Property<String>
    @get:OutputDirectory abstract val outputDirectory: DirectoryProperty

    @TaskAction fun copy() {
        val target = outputDirectory.get().asFile.resolve(folder.get())
        outputDirectory.get().asFile.deleteRecursively()
        target.mkdirs()
        // CHANGELOG.android.md -> CHANGELOG.md, CHANGELOG.android.de.md -> CHANGELOG.de.md.
        sources.files.filter { it.isFile }.forEach {
            it.copyTo(target.resolve(it.name.replaceFirst("CHANGELOG.android.", "CHANGELOG.")), overwrite = true)
        }
    }
}

val changelogAssets = tasks.register<ChangelogAssetsTask>("changelogAssets") {
    folder.set("changelog")
    sources.from(rootProject.fileTree(rootProject.projectDir) { include("CHANGELOG.android.md", "CHANGELOG.android.*.md") })
    sources.from(rootProject.fileTree("changelog-media"))
    outputDirectory.set(layout.buildDirectory.dir("generated/changelog/main"))
}

val iosChangelogFixtureAssets = tasks.register<ChangelogAssetsTask>("iosChangelogFixtureAssets") {
    folder.set("changelog-fixtures/ios")
    val iosApp = rootProject.projectDir.resolve("../Sync.md")
    sources.from(iosApp.resolve("CHANGELOG.md"), iosApp.resolve("Resources/previously-cloned-delete-mobile-optimized.mp4"))
    outputDirectory.set(layout.buildDirectory.dir("generated/changelog/debug"))
}

androidComponents {
    onVariants { variant ->
        variant.sources.assets?.addGeneratedSourceDirectory(changelogAssets, ChangelogAssetsTask::outputDirectory)
        if (variant.buildType == "debug") {
            variant.sources.assets?.addGeneratedSourceDirectory(iosChangelogFixtureAssets, ChangelogAssetsTask::outputDirectory)
        }
    }
}

// ScrawlKit in debug builds: hold three fingers to record the screen, your voice and touches and
// send them to your coding agent through Scrawl on the Mac. It comes from ~/.m2
// (`./gradlew publishToMavenLocal` in a Scrawl checkout's android/; see docs/scrawl.md) and is left out where that isn't
// there (CI); release builds never include it.
val scrawlKitAvailable = File(System.getProperty("user.home"), ".m2/repository/dev/kitlangton/scrawl/scrawlkit-autoinstall/0.1.0").isDirectory

dependencies {
    if (scrawlKitAvailable) debugImplementation("dev.kitlangton.scrawl:scrawlkit-autoinstall:0.1.0")
    // Project modules
    implementation(project(":core"))
    implementation(libs.gson)
    implementation(libs.billing)
    implementation(libs.play.review.ktx)
    implementation("com.google.firebase:firebase-messaging:25.0.1")
    implementation("androidx.work:work-runtime-ktx:2.12.0")
    // Foldable posture and hinge bounds (FoldingFeature) for the adaptive layouts.
    implementation("androidx.window:window:1.5.1")
    androidTestImplementation("androidx.work:work-testing:2.12.0")
    
    // Compose
    val composeBom = platform(libs.androidx.compose.bom)
    implementation(composeBom)
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    debugImplementation(libs.androidx.compose.ui.tooling)
    debugImplementation(libs.androidx.compose.ui.test.manifest)
    
    // Navigation
    implementation(libs.androidx.navigation.compose)
    
    // Lifecycle and ViewModel
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    
    // Activity
    implementation(libs.androidx.activity.compose)
    
    // Hilt
    implementation(libs.hilt.android)
    kapt(libs.hilt.android.compiler)
    // Hilt bundles an older kotlin-metadata-jvm that cannot read newer Kotlin metadata.
    kapt(libs.kotlin.metadata.jvm)
    implementation(libs.androidx.hilt.navigation.compose)
    
    // Browser (Custom Tabs for GitHub OAuth)
    implementation(libs.androidx.browser)

    // Coroutines
    implementation(libs.coroutines.android)
    
    // Android core
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.appcompat)
    implementation(libs.com.google.android.material)
    
    // Testing
    testImplementation(libs.junit)
    testImplementation(libs.truth)
    testImplementation(libs.mockito.core)
    testImplementation(libs.mockito.kotlin)
    testImplementation(libs.coroutines.test)
    testImplementation(libs.jgit)
    androidTestImplementation(libs.jgit)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.test.espresso.core)
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.4.1")
    androidTestImplementation(platform(composeBom))
    androidTestImplementation(libs.androidx.compose.ui.test.junit4)
}
