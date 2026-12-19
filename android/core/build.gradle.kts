plugins {
    alias(libs.plugins.kotlin.jvm)
}

java {
    sourceCompatibility = JavaVersion.VERSION_11
    targetCompatibility = JavaVersion.VERSION_11
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
    }
}

dependencies {
    // Core
    implementation(libs.coroutines.core)
    implementation(libs.gson)

    // JGit — pure-Java git implementation (no system git binary needed on Android)
    implementation(libs.jgit)
    implementation(libs.jsch)
    implementation(libs.bouncycastle)

    // Testing
    testImplementation(libs.junit)
    testImplementation(libs.truth)
    testImplementation(libs.mockito.core)
    testImplementation(libs.mockito.kotlin)
    testImplementation(libs.coroutines.test)
}

tasks.test {
    useJUnit()
    // ChangelogParserTest reads these; rerun it when the changelog or versionName changes.
    inputs.file("../CHANGELOG.android.md").withPathSensitivity(PathSensitivity.RELATIVE)
    inputs.file("../app/build.gradle.kts").withPathSensitivity(PathSensitivity.RELATIVE)
}
