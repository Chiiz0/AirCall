import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

plugins {
    id("com.android.application")
}

// This field trial is process-wide in the pinned WebRTC SDK. Select a known
// profile at build time, never reinitialize libwebrtc during a call.
val netEqHistoryMs = providers.gradleProperty("netEqHistoryMs").orElse("500").get()
require(netEqHistoryMs in setOf("500", "2000")) { "netEqHistoryMs must be 500 or 2000" }

android {
    namespace = "com.cellbridge.agent"
    compileSdk = 34

    defaultConfig {
        buildConfigField("int", "NETEQ_HISTORY_MS", netEqHistoryMs)
        applicationId = "com.cellbridge.agent"
        minSdk = 33
        targetSdk = 34
        versionCode = (System.getenv("ANDROID_VERSION_CODE")?.toIntOrNull()) ?: 2
        versionName = System.getenv("ANDROID_VERSION_NAME") ?: "1.1.0-universal"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildFeatures { buildConfig = true }

    signingConfigs {
        val keystorePath = System.getenv("ANDROID_KEYSTORE_PATH")
        if (!keystorePath.isNullOrBlank() && file(keystorePath).exists()) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD").orEmpty()
                keyAlias = System.getenv("ANDROID_KEY_ALIAS").orEmpty()
                keyPassword = System.getenv("ANDROID_KEY_PASSWORD").orEmpty()
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // Always sign release APK (using CI release keystore if configured, or debug key for local testing)
            // because Android PackageManager strictly rejects unsigned APKs mounted under /system/priv-app!
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
        debug {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.google.android.material:material:1.12.0")

    // Unlock hidden Android 13+ Call Redirection & Telephony APIs on ColorOS (PHB110)
    implementation("org.lsposed.hiddenapibypass:hiddenapibypass:4.3")


    // TLS 1.3 + mTLS WebSocket transport
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // Protobuf Lite wire runtime matching proto/cellbridge/v1/bridge.proto
    implementation("com.google.protobuf:protobuf-javalite:4.35.1")

    // Structured concurrency for audio tap, hardware guardian & signaling loops
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.8.1")
}

// The SDK calls private methods on two hard-coded Java classes via JNI.
// Replace only those endpoints at build time, never start a hardware AudioRecord
// and then try to detach it. Keep the upstream SDK and all four native ABIs.
val rtcSdk = configurations.create("rtcSdk") {
    isCanBeConsumed = false
    isTransitive = false
}
dependencies.add(rtcSdk.name, "io.getstream:stream-webrtc-android:1.3.10@aar")

abstract class DigitalRtc : DefaultTask() {
    @get:InputFile @get:PathSensitive(PathSensitivity.NONE)
    abstract val input: RegularFileProperty
    @get:OutputFile abstract val output: RegularFileProperty

    @TaskAction
    fun generate() {
        val aar = input.get().asFile
        val digest = MessageDigest.getInstance("SHA-256").digest(aar.readBytes()).joinToString("") { "%02x".format(it) }
        check(digest == "afa3b0feaa2902f6ece10e67ce3b7e6d9def18a86b73f0c6a524209cb938aa96") {
            "Revalidate digital ADM Java/JNI signatures before updating stream-webrtc"
        }
        val replaced = setOf("org/webrtc/audio/WebRtcAudioRecord", "org/webrtc/audio/WebRtcAudioTrack")
        val found = mutableSetOf<String>()
        val target = output.get().asFile
        target.parentFile.mkdirs()
        ZipOutputStream(target.outputStream().buffered()).use { out ->
            ZipInputStream(aar.inputStream().buffered()).use { src ->
                while (true) {
                    val name = src.nextEntry?.name ?: break
                    out.putNextEntry(ZipEntry(name).apply { time = 0L })
                    if (name == "classes.jar") {
                        val bytes = ByteArrayOutputStream()
                        ZipOutputStream(bytes).use { jar ->
                            ZipInputStream(src.readBytes().inputStream()).use { entries ->
                                while (true) {
                                    val path = entries.nextEntry?.name ?: break
                                    val owner = path.removeSuffix(".class").substringBefore('$')
                                    if (owner in replaced) {
                                        if (path == "$owner.class") found.add(owner)
                                        continue
                                    }
                                    jar.putNextEntry(ZipEntry(path).apply { time = 0L })
                                    entries.copyTo(jar)
                                    jar.closeEntry()
                                }
                            }
                        }
                        bytes.writeTo(out)
                    } else src.copyTo(out)
                    out.closeEntry()
                }
            }
        }
        check(found == replaced) { "Unexpected WebRTC audio endpoints" }
    }
}

val prepareDigitalRtc = tasks.register<DigitalRtc>("prepareDigitalRtc") {
    input.set(layout.file(rtcSdk.elements.map { it.single().asFile }))
    output.set(layout.buildDirectory.file("digital-adm/stream-webrtc-digital.aar"))
}
dependencies.add("implementation", files(prepareDigitalRtc))
