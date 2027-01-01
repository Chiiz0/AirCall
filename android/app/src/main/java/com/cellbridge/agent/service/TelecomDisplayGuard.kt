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
import kotlin.concurrent.thread
import kotlin.math.abs

/** The signaling FIFO arms the guard. The Telecom callback consumes it exactly once. */
internal class DisconnectWatch {
    private var outgoing: String? = null
    @Volatile private var generation = 0L

    @Synchronized fun arm(id: String?) {
        generation++
        outgoing = id
    }

    @Synchronized fun take(id: String): Long? {
        if (outgoing != id) return null
        outgoing = null
        return generation
    }

    fun current(token: Long) = generation == token
}

/** ColorOS wakes even a locked headless dialer at disconnect. Never override the
 * display controller or inject POWER. An explicit, recent Telecom wake must be
 * corroborated by both clocks. Unknown firmware formats fail open (leave it on). */
internal object DisconnectWake {
    const val WINDOW_MS = 2_500L
    private val stamp = DateTimeFormatter.ofPattern("MM-dd HH:mm:ss.SSS", Locale.ROOT)
    private val wakeTime = Regex("""mLastWakeTime=(\d+)""")
    private val activity = Regex("""lastUserActivityTime=(\d+)""")
    private const val marker = """screenwake=1000:"oplusTelecomPokeUserActivity""""

    enum class Check(val retry: Boolean = false) {
        SCREEN_OFF(true), DRAINING(true), JUST_WOKE(true),
        CANCELLED, NEW_CALL, UNLOCKED, EXPIRED, UNKNOWN_WAKE, CLOCK_MISMATCH, USER_ACTIVITY, READY
    }

    fun inspect(
        evidence: String, endedMs: Long, wallMs: Long, uptimeMs: Long, zone: ZoneId = ZoneId.systemDefault()
    ): Check {
        if (wallMs - endedMs !in 0L..WINDOW_MS) return Check.EXPIRED
        val line = evidence.lineSequence().lastOrNull { "screenwake=" in it }?.trim() ?: return Check.UNKNOWN_WAKE
        if (!line.contains(marker)) return Check.UNKNOWN_WAKE
        val wake = wakeTime.find(evidence)?.groupValues?.get(1)?.toLongOrNull() ?: return Check.UNKNOWN_WAKE
        val last = activity.find(evidence)?.groupValues?.get(1)?.toLongOrNull() ?: return Check.UNKNOWN_WAKE
        // OPlus follows its wake with userActivity. A later gesture is a veto.
        if (last - wake !in 0L..200L) return Check.USER_ACTIVITY
        val age = uptimeMs - wake
        if (age !in 0L..WINDOW_MS) return Check.EXPIRED
        val at = wallMs - age
        if (abs(at - endedMs) > 1_500L) return Check.CLOCK_MISMATCH
        // Battery history has wall time without a year. Compare its whole second
        // with the clock projection, allowing for the Binder round trip.
        if (listOf(-200L, 0L, 200L).none {
            line.startsWith(stamp.format(Instant.ofEpochMilli(at + it).atZone(zone)).take(14) + ".")
        }) return Check.CLOCK_MISMATCH
        return if (age < 100L) Check.JUST_WOKE else Check.READY
    }

    // Keep only the timestamp and the final wake attribution. Wake locks may
    // precede the marker, so never crop the source line by column number.
    const val POWER = "dumpsys power | grep -E 'mLastWakeTime=|lastUserActivityTime=' | head -n 2"
    const val EVIDENCE = "dumpsys batterystats --history | grep -F screenwake= | tail -n 1 | " +
        """sed -n 's/^[[:space:]]*\([0-9-]* [0-9:.]*\).*\(screenwake=[0-9]*:"[^"]*"\).*/\1 \2/p'; """ + POWER

    // Root startup can take time. Avoid sleeping through a new wake or touch
    // arriving after the evidence check. Only decimal timestamps reach the shell.
    fun sleepCommand(evidence: String): String {
        val wake = requireNotNull(wakeTime.find(evidence)).groupValues[1]
        val last = requireNotNull(activity.find(evidence)).groupValues[1]
        return "now=\$($POWER); echo \"\$now\" | grep -qF 'mLastWakeTime=$wake ' && " +
            "echo \"\$now\" | grep -qF 'lastUserActivityTime=$last ' && cmd input keyevent KEYCODE_SLEEP"
    }
}

internal class TelecomDisplayGuard(private val context: Context, private val settings: QuietGatewaySettings) {
    private val watch = DisconnectWatch()
    @Volatile var accessReady: Boolean? = null
        private set

    // An ADB root shell does not imply that the gateway UID has been granted su.
    // Called off the UI and call control threads. No key events during the check.
    fun checkAccess() {
        if (!settings.enabled || !settings.hasCallVibration) return
        val ready = runCatching {
            val data = root("id -u; " + DisconnectWake.POWER).orEmpty()
            data.lineSequence().firstOrNull()?.trim() == "0" &&
                "mLastWakeTime=" in data && "lastUserActivityTime=" in data
        }.getOrDefault(false)
        accessReady = ready
        Log.i("AirCallDisplay", "Gateway root power check ready=$ready")
    }

    fun begin(callId: String, outbound: Boolean) {
        watch.arm(callId.takeIf { outbound && settings.enabled && settings.hasCallVibration })
    }

    fun cancel() = watch.arm(null)

    fun removed(callId: String, idle: () -> Boolean) {
        val token = watch.take(callId) ?: return
        val ended = System.currentTimeMillis()
        val start = SystemClock.elapsedRealtime()
        thread(name = "AirCall-DisplayRestore", isDaemon = true) {
            fun elapsed() = SystemClock.elapsedRealtime() - start
            fun skipped(reason: String) {
                Log.i("AirCallDisplay", "Skipped display restore reason=$reason elapsedMs=${elapsed()}")
            }
            fun check() = when {
                !watch.current(token) || !settings.enabled -> DisconnectWake.Check.CANCELLED
                elapsed() > DisconnectWake.WINDOW_MS -> DisconnectWake.Check.EXPIRED
                BridgeInCallService.hasActiveCalls() || BridgeInCallService.hasPendingOutboundCall() ->
                    DisconnectWake.Check.NEW_CALL
                !context.getSystemService(KeyguardManager::class.java).isKeyguardLocked -> DisconnectWake.Check.UNLOCKED
                !idle() || context.getSystemService(TelecomManager::class.java).isInCall -> DisconnectWake.Check.DRAINING
                !context.getSystemService(PowerManager::class.java).isInteractive -> DisconnectWake.Check.SCREEN_OFF
                else -> DisconnectWake.Check.READY
            }

            runCatching {
                // onCallRemoved, Telecom's idle state and the OEM wake are not ordered.
                // Retry only unsettled states. A veto or an unknown cause is final.
                val attempts = longArrayOf(150, 350, 700, 1_200)
                for (at in attempts) {
                    Thread.sleep((at - elapsed()).coerceAtLeast(0))
                    var state = check()
                    if (state == DisconnectWake.Check.READY) {
                        val evidence = root(DisconnectWake.EVIDENCE) ?: return@thread skipped("NO_EVIDENCE")
                        state = DisconnectWake.inspect(evidence, ended, System.currentTimeMillis(), SystemClock.uptimeMillis())
                        if (state == DisconnectWake.Check.READY) {
                            val finalState = check()
                            if (finalState != DisconnectWake.Check.READY) return@thread skipped(finalState.name)
                            val budget = DisconnectWake.WINDOW_MS - elapsed()
                            if (budget <= 0) return@thread skipped("EXPIRED")
                            if (root(DisconnectWake.sleepCommand(evidence), budget) == null) {
                                return@thread skipped("CHANGED_OR_DENIED")
                            }
                            Log.i("AirCallDisplay", "Requested sleep after locked Telecom wake elapsedMs=${elapsed()}")
                            return@thread
                        }
                    }
                    if (!state.retry || at == attempts.last()) return@thread skipped(state.name)
                }
            }.onFailure { skipped("CHECK_FAILED") }
        }
    }

    private fun root(command: String, budgetMs: Long = 1_400): String? {
        val process = ProcessBuilder("su", "-c", command).start()
        return try {
            if (!process.waitFor(minOf(1_400, budgetMs), TimeUnit.MILLISECONDS) || process.exitValue() != 0) return null
            process.inputStream.bufferedReader().use { it.readText() }
        } finally {
            if (process.isAlive) process.destroyForcibly()
        }
    }
}
