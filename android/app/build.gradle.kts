plugins {
    id("com.android.application")
}

android {
    namespace = "com.cellbridge.agent"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.cellbridge.agent"
        minSdk = 33
        targetSdk = 34
        versionCode = 1
        versionName = "1.0.0-phb110"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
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

    // WebRTC engine with custom JavaAudioDeviceModule (Opus 48kHz, software AEC/NS disabled)
    implementation("io.getstream:stream-webrtc-android:1.3.10")

    // TLS 1.3 + mTLS WebSocket transport
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // Protobuf Lite wire runtime matching proto/cellbridge/v1/bridge.proto
    implementation("com.google.protobuf:protobuf-javalite:4.35.1")

    // Structured concurrency for audio tap, hardware guardian & signaling loops
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.8.1")
}
