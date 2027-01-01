package com.cellbridge.agent.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

class BootCompletedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        Log.i("BootReceiver", "Starting BridgeForegroundService on action=${intent?.action}")
        runCatching {
            BridgeForegroundService.ensureRunning(context.applicationContext)
        }.onFailure { err ->
            Log.w("BootReceiver", "Deferred service start on ${intent?.action}: ${err.message}")
        }
    }
}
