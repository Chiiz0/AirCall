package com.cellbridge.agent.service

import android.app.KeyguardManager
import android.content.Context
import android.os.PowerManager
import android.os.SystemClock
import android.telecom.TelecomManager
import android.util.Log
import com.cellbridge.agent.config.QuietGatewaySettings
import com.cellbridge.agent.telecom.BridgeInCallService
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread
import kotlin.math.abs

/** ColorOS wakes even a locked headless dialer at disconnect. Never override the
 * display controller or inject POWER. An explicit, recent Telecom wake must be
 * corroborated by both clocks. Unknown firmware formats fail open (leave it on). */
internal object DisconnectWake {
    private val stamp = DateTimeFormatter.ofPattern("MM-dd HH:mm:ss.SSS", Locale.ROOT)
    private val wakeTime = Regex("""mLastWakeTime=(\d+)""")
    private val activity = Regex("""lastUserActivityTime=(\d+)""")
    private const val marker = """screenwake=1000:"oplusTelecomPokeUserActivity""""

    fun confirmed(
        evidence: String, endedMs: Long, wallMs: Long, uptimeMs: Long, zone: ZoneId = ZoneId.systemDefault()
    ): Boolean {
        if (wallMs - endedMs !in 0L..2_500L) return false
        val line = evidence.lineSequence().lastOrNull { "screenwake=" in it }?.trim() ?: return false
        if (!line.contains(marker)) return false
        val wake = wakeTime.find(evidence)?.groupValues?.get(1)?.toLongOrNull() ?: return false
        val last = activity.find(evidence)?.groupValues?.get(1)?.toLongOrNull() ?: return false
        // OPlus follows its wake with userActivity. A later gesture is a veto.
        if (uptimeMs - wake !in 100L..2_500L || last - wake !in 0L..200L) return false
        val at = wallMs - (uptimeMs - wake)
        if (abs(at - endedMs) > 1_500L) return false
        // Battery history has wall time without a year. Compare its whole second
        // with the clock projection, allowing for the Binder round trip.
        return listOf(-200L, 0L, 200L).any {
            line.startsWith(stamp.format(Instant.ofEpochMilli(at + it).atZone(zone)).take(14) + ".")
        }
    }
}

internal class TelecomDisplayGuard(private val context: Context, private val settings: QuietGatewaySettings) {
    private val generation = AtomicLong()
    private var outgoing: String? = null

    fun begin(callId: String, outbound: Boolean) {
        generation.incrementAndGet()
        outgoing = if (outbound && settings.enabled && settings.hasCallVibration) callId else null
    }

    fun cancel() {
        generation.incrementAndGet()
        outgoing = null
    }

    fun ended(callId: String, idle: () -> Boolean) {
        if (outgoing != callId) return
        outgoing = null
        val token = generation.get()
        val ended = System.currentTimeMillis()
        thread(name = "AirCall-DisplayRestore", isDaemon = true) {
            fun safe(): Boolean = generation.get() == token && settings.enabled && idle() &&
                context.getSystemService(PowerManager::class.java).isInteractive &&
                context.getSystemService(KeyguardManager::class.java).isKeyguardLocked &&
                !BridgeInCallService.hasActiveCalls() && !BridgeInCallService.hasPendingOutboundCall() &&
                !context.getSystemService(TelecomManager::class.java).isInCall
            runCatching {
                Thread.sleep(450)
                if (!safe()) return@thread
                // Filter on-device. Only the latest wake attribution and two timestamps enter the app.
                val evidence = root(
                    "dumpsys batterystats --history | grep -F screenwake= | tail -n 1 | cut -c1-100; " +
                        "dumpsys power | grep -E 'mLastWakeTime=|lastUserActivityTime=' | head -n 2"
                ) ?: return@thread
                if (DisconnectWake.confirmed(evidence, ended, System.currentTimeMillis(), SystemClock.uptimeMillis()) &&
                    safe() && root("cmd input keyevent KEYCODE_SLEEP") != null
                ) Log.i("AirCallDisplay", "Restored sleep after locked Telecom wake")
            }.onFailure { Log.w("AirCallDisplay", "Skipped display restore") }
        }
    }

    private fun root(command: String): String? {
        val process = ProcessBuilder("su", "-c", command).start()
        return try {
            if (!process.waitFor(1_400, TimeUnit.MILLISECONDS) || process.exitValue() != 0) return null
            process.inputStream.bufferedReader().use { it.readText() }
        } finally {
            if (process.isAlive) process.destroyForcibly()
        }
    }
}
