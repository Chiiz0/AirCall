package com.cellbridge.agent.audio

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.os.Process
import android.util.Log

/**
 * Telecom's ToneGenerator is a separate player. On ColorOS its DTMF volume aliases
 * the voice stream, whose minimum index during a call is 1. Divert only system
 * signalling tones to a non-rendering submix while placing a bridged call.
 * Neither TELEPHONY_RX, our uplink nor media from other apps matches this rule.
 */
internal class TelecomRingbackRoute(private val context: Context) {
    private val manager = context.getSystemService(AudioManager::class.java)
    private var policy: Any? = null
    private var sink: AudioRecord? = null

    @Synchronized
    fun start(): Boolean {
        if (policy != null) return runCatching {
            sink?.recordingState == AudioRecord.RECORDSTATE_RECORDING &&
                sink?.routedDevice?.type == AudioDeviceInfo.TYPE_REMOTE_SUBMIX
        }.getOrDefault(false)
        return runCatching {
            // System APIs gated by MODIFY_AUDIO_ROUTING, like the call redirection APIs.
            val pkg = "android.media.audiopolicy."
            val ruleClass = Class.forName(pkg + "AudioMixingRule")
            val ruleBuilder = Class.forName(pkg + "AudioMixingRule\$Builder")
            val rules = ruleBuilder.getConstructor().newInstance()
            val addRule = ruleBuilder.getMethod("addMixRule", Int::class.javaPrimitiveType, Any::class.java)
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING).build()
            addRule.invoke(rules, ruleClass.getField("RULE_MATCH_ATTRIBUTE_USAGE").getInt(null), attrs)
            addRule.invoke(rules, ruleClass.getField("RULE_MATCH_UID").getInt(null), Process.SYSTEM_UID)
            val rule = ruleBuilder.getMethod("build").invoke(rules)

            val mixClass = Class.forName(pkg + "AudioMix")
            val mixBuilder = Class.forName(pkg + "AudioMix\$Builder")
            val builder = mixBuilder.getConstructor(ruleClass).newInstance(rule)
            val format = AudioFormat.Builder().setSampleRate(48000)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build()
            mixBuilder.getMethod("setFormat", AudioFormat::class.java).invoke(builder, format)
            mixBuilder.getMethod("setRouteFlags", Int::class.javaPrimitiveType)
                .invoke(builder, mixClass.getField("ROUTE_FLAG_LOOP_BACK").getInt(null))
            val mix = mixBuilder.getMethod("build").invoke(builder)

            val policyClass = Class.forName(pkg + "AudioPolicy")
            val policyBuilder = Class.forName(pkg + "AudioPolicy\$Builder")
            val config = policyBuilder.getConstructor(Context::class.java).newInstance(context)
            policyBuilder.getMethod("addMix", mixClass).invoke(config, mix)
            val registered = policyBuilder.getMethod("build").invoke(config)
            val result = AudioManager::class.java.getMethod("registerAudioPolicy", policyClass)
                .invoke(manager, registered)
            check(result == 0) { "registerAudioPolicy returned $result" }
            policy = registered
            // Starting the sink connects the submix output. No tone samples are saved.
            val record = policyClass.getMethod("createAudioRecordSink", mixClass)
                .invoke(registered, mix) as AudioRecord
            sink = record
            record.startRecording()
            check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING &&
                record.routedDevice?.type == AudioDeviceInfo.TYPE_REMOTE_SUBMIX) {
                "Signalling sink not routed to remote submix"
            }
            Log.i(TAG, "Telecom signalling routed to remote submix")
        }.onFailure {
            Log.w(TAG, "Telecom signalling submix unavailable: ${it.cause ?: it}")
            stop()
        }.isSuccess
    }

    @Synchronized
    fun stop() {
        val registered = policy ?: return
        policy = null
        sink.stopAndRelease()
        sink = null
        runCatching {
            AudioManager::class.java.getMethod("unregisterAudioPolicy", registered.javaClass)
                .invoke(manager, registered)
        }.onFailure { Log.w(TAG, "Failed to unregister signalling submix", it) }
    }

    private companion object {
        const val TAG = "TelecomRingbackRoute"
    }
}
