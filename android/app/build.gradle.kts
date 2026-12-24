plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
}

android {
    namespace = "com.monroestone.connectandroid"
    compileSdk = 36

    defaultConfig {
        // Matches the Mac app's bundle identifier so the Mac app can find and grant this app.
        applicationId = "com.monroestone.connectandroid"
        minSdk = 30 // Wireless debugging arrived in Android 11.
        targetSdk = 36
        versionCode = 2
        versionName = "0.2.0"
    }

    buildTypes {
        debug {
            // Installs beside the F-Droid release, which is signed with another key.
            applicationIdSuffix = ".dev"
            resValue("string", "app_name", "Connect Android (test)")
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.appcompat)
    implementation(libs.material)
    testImplementation(libs.junit)
}
