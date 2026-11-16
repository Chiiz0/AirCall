package com.cellbridge.agent

import android.app.Application
import android.content.Context
import android.os.Build
import android.util.Log
import org.lsposed.hiddenapibypass.HiddenApiBypass

class CellBridgeApplication : Application() {

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        unlockHiddenApis()
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        Log.i(TAG, "CellBridgeApplication initialized on ${Build.MANUFACTURER} ${Build.MODEL} (SDK ${Build.VERSION.SDK_INT})")
    }

    companion object {
        private const val TAG = "CellBridgeApp"

        @Volatile
        lateinit var instance: CellBridgeApplication
            private set

        @Volatile
        var hiddenApiUnlocked: Boolean = false
            private set

        fun unlockHiddenApis() {
            if (hiddenApiUnlocked) return
            runCatching {
                HiddenApiBypass.addHiddenApiExemptions("L")
                hiddenApiUnlocked = true
                Log.i(TAG, "HiddenApiBypass unlocked all L* hidden framework signatures")
            }.onFailure { err ->
                Log.e(TAG, "HiddenApiBypass failed: ${err.message}", err)
            }
        }
    }
}
