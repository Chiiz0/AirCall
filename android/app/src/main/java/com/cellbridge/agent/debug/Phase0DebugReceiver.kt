package com.cellbridge.agent.debug

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.telecom.DualSimTelecomController

/**
 * Phase 0 ADB verification harness for OnePlus 11 (PHB110 / SM8550):
 * 1. ACTION_PHASE0_DIAL: dials carrier hotline (10086 / 10010) on specified SIM slot.
 * 2. ACTION_PHASE0_AUDIO_PROBE: engages MODE_CALL_REDIRECT, captures downlink to WAV, and injects uplink tone.
 */
class Phase0DebugReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val appCtx = context.applicationContext
        BridgeForegroundService.ensureRunning(appCtx)

        when (action) {
            ACTION_PHASE0_DIAL -> {
                val number = intent.getStringExtra("number")?.ifBlank { "10086" } ?: "10086"
                val slot = intent.getIntExtra("slot", 0)
                val subId = intent.getIntExtra("sub_id", -1)
                val ok = DualSimTelecomController(appCtx).placeOutgoingCall(
                    calleeNumber = number,
                    subId = subId,
                    slotIndex = slot
                )
                Log.i(TAG, "ACTION_PHASE0_DIAL number=$number slot=$slot subId=$subId placed=$ok")
            }

            ACTION_PHASE0_AUDIO_PROBE -> {
                val wavOut = intent.getStringExtra("wav_out") ?: "/data/local/tmp/downlink.wav"
                val wavIn = intent.getStringExtra("wav_in") ?: "/data/local/tmp/test_tone.wav"
                val durationSec = intent.getIntExtra("duration_sec", 15)
                val engine = BridgeForegroundService.instance?.getAudioEngine()
                    ?: probeFallbackEngine ?: AdaptiveCallAudioEngine(appCtx).also { probeFallbackEngine = it }

                Log.i(TAG, "Starting Phase 0 audio probe: out=$wavOut in=$wavIn duration=${durationSec}s")
                engine.startPhase0WavProbe(
                    wavOutPath = wavOut,
                    wavInPath = wavIn,
                    durationSec = durationSec
                ) { ok, summary ->
                    Log.i(TAG, "Phase 0 probe completed ok=$ok -> $summary")
                }
            }

            ACTION_PHASE0_STOP_PROBE -> {
                BridgeForegroundService.instance?.getAudioEngine()?.stopCallBridge()
                probeFallbackEngine?.stopCallBridge()
                Log.i(TAG, "Stopped Phase 0 audio probe")
            }

            ACTION_PHASE0_PROVISION -> {
                val path = intent.getStringExtra("file") ?: GatewayConfig.DEFAULT_PROVISION_PATH
                val ok = GatewayConfig(appCtx).loadFromProvisionFile(path)
                Log.i(TAG, "ACTION_PHASE0_PROVISION path=$path applied=$ok")
                if (ok) {
                    BridgeForegroundService.ensureRunning(appCtx, reloadConfig = true)
                }
            }
        }
    }

    companion object {
        private const val TAG = "Phase0Probe"
        const val ACTION_PHASE0_DIAL = "com.cellbridge.agent.ACTION_PHASE0_DIAL"
        const val ACTION_PHASE0_AUDIO_PROBE = "com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE"
        const val ACTION_PHASE0_STOP_PROBE = "com.cellbridge.agent.ACTION_PHASE0_STOP_PROBE"
        const val ACTION_PHASE0_PROVISION = "com.cellbridge.agent.ACTION_PHASE0_PROVISION"

        @Volatile
        private var probeFallbackEngine: AdaptiveCallAudioEngine? = null
    }
}
