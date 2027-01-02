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
import kotlin.concurrent.thread
import kotlin.math.abs

/** One answer and one removal per owner. A removal retires an in-flight answer
 * check even if the same call's media teardown is blocking the signaling FIFO. */
internal class CallDisplayWatch {
    private var owner: String? = null
    private var incoming = false
    @Volatile private var generation = 0L

    @Synchronized fun arm(id: String?, outbound: Boolean = true) {
        generation++
        owner = id
        incoming = !outbound
    }

    @Synchronized fun answer(id: String): Long? {
        if (!incoming || owner != id) return null
        incoming = false
        return generation
    }

    @Synchronized fun remove(id: String): Long? {
        if (owner != id) return null
        owner = null
        return ++generation
    }

    @Synchronized fun owns(id: String) = owner == id
    @Synchronized fun waiting(id: String): Long? = generation.takeIf { owner == id }

    fun current(token: Long) = generation == token
}

/** Only the system's OPlus Telecom wake on a locked phone is eligible. */
internal object TelecomWake {
    const val WINDOW_MS = 2_500L
    private val stamp = DateTimeFormatter.ofPattern("MM-dd HH:mm:ss.SSS", Locale.ROOT)
    private val wakeTime = Regex("""mLastWakeTime=(\d+)""")
    private val activity = Regex("""lastUserActivityTime=(\d+)""")
    private const val DETAIL = "oplusTelecomPokeUserActivity"
    private const val MARKER = "screenwake=1000:\"$DETAIL\""
    private val logTime = Regex("""^(\d+)\.(\d{3})\s+1000\s+""")
    private val eventTime = Regex("""\beventTime=(\d+),""")

    enum class Check(val retry: Boolean = false) {
        SCREEN_OFF(true), DRAINING(true), JUST_WOKE(true),
        CANCELLED, NEW_CALL, UNLOCKED, EXPIRED, UNKNOWN_WAKE, CLOCK_MISMATCH, USER_ACTIVITY, READY
    }

    private fun matchesWallTime(line: String, at: Long, zone: ZoneId): Boolean =
        listOf(-1L, 0L, 1L).any { day ->
            // The battery timestamp omits the year. Compare milliseconds, including
            // a possible minute, date or year rollover within the tolerance.
            val local = Instant.ofEpochMilli(at).atZone(zone).plusDays(day)
            val prefix = stamp.format(local).take(6)
            if (!line.startsWith(prefix)) return@any false
            val time = runCatching { java.time.LocalTime.parse(line.substring(6, 18)) }.getOrNull()
                ?: return@any false
            abs(local.with(time).toInstant().toEpochMilli() - at) <= 200L
        }

    // This ROM logs both the wake issuer and the exact PowerManager uptime.
    // A missing pair can use the slower battery history path. An observed
    // different wake (power button, lift, fingerprint, etc.) is a hard veto.
    fun inspect(
        evidence: String, eventMs: Long, wallMs: Long, uptimeMs: Long, zone: ZoneId = ZoneId.systemDefault()
    ): Check {
        if (wallMs - eventMs !in 0L..WINDOW_MS) return Check.EXPIRED
        val (wake, last) = sample(evidence) ?: return Check.UNKNOWN_WAKE
        if (last - wake !in 0L..200L || last > uptimeMs) return Check.USER_ACTIVITY
        val age = uptimeMs - wake
        if (age !in 0L..WINDOW_MS) return Check.EXPIRED
        val at = wallMs - age
        if (abs(at - eventMs) > 1_500L) return Check.CLOCK_MISMATCH

        val logs = evidence.lineSequence().filter { "Waking up from " in it || "onWakeFullnessChanged:" in it }
            .map { it.trim() }.toList()
        if (logs.isNotEmpty()) {
            if (logs.size != 2 ||
                !logs[0].contains("PowerManagerService: Waking up from ") ||
                !logs[0].endsWith("(uid=1000, reason=WAKE_REASON_APPLICATION, details=$DETAIL)...") ||
                !logs[1].contains("OplusPowerManagerServiceFeature: onWakeFullnessChanged: wakefulness=1, reason=2,") ||
                !logs[1].endsWith(", details=$DETAIL")) return Check.UNKNOWN_WAKE
            if (eventTime.find(logs[1])?.groupValues?.get(1)?.toLongOrNull() != wake) return Check.CLOCK_MISMATCH
            for (line in logs) {
                val match = logTime.find(line) ?: return Check.UNKNOWN_WAKE
                val logged = match.groupValues[1].toLong() * 1000 + match.groupValues[2].toLong()
                if (abs(logged - at) > 200L) return Check.CLOCK_MISMATCH
            }
            return Check.READY
        }

        val line = evidence.lineSequence().lastOrNull { "screenwake=" in it }?.trim() ?: return Check.UNKNOWN_WAKE
        if (!line.contains(MARKER)) return Check.UNKNOWN_WAKE
        if (!matchesWallTime(line, at, zone)) return Check.CLOCK_MISMATCH
        return if (age < 100L) Check.JUST_WOKE else Check.READY
    }

    const val POWER = "dumpsys power | grep -E 'mLastWakeTime=|lastUserActivityTime=' | head -n 2"
    // Never export a general log stream. Only the last two system_server power
    // events enter this process. Both commands are read-only and run in parallel.
    const val FAST = "logcat -d -b system -v epoch -v uid --pid=\$(pidof system_server) " +
        "-s OplusPowerManagerServiceFeature:D PowerManagerService:I 2>/dev/null | " +
        "grep -E 'Waking up from |onWakeFullnessChanged: wakefulness=1,' | tail -n 2 & $POWER; wait"
    const val EVIDENCE = "dumpsys batterystats --history | grep -F screenwake= | tail -n 1 | " +
        """sed -n 's/^[[:space:]]*\([0-9-]* [0-9:.]*\).*\(screenwake=[0-9]*:"[^"]*"\).*/\1 \2/p'; """ + POWER

    // Re-read both exact timestamps immediately before sleeping. No POWER key
    // event (which can hang up a call), brightness change or forced panel state.
    data class Sample(val wake: Long, val last: Long) {
        fun delayedActivity(next: Sample): Boolean =
            next.wake == wake && next.last > last && next.last - wake in 0L..200L
    }

    fun sample(text: String): Sample? {
        val wake = wakeTime.find(text)?.groupValues?.get(1)?.toLongOrNull() ?: return null
        val last = activity.find(text)?.groupValues?.get(1)?.toLongOrNull() ?: return null
        return Sample(wake, last)
    }

    const val CHANGED = "ACTIVITY_CHANGED"

    fun sleepCommand(sample: Sample, deadlineMs: Long): String =
        guardedSleep(sample.wake.toString(), sample.last.toString(), (deadlineMs / 10).toString())

    internal fun guardedSleep(wake: String, last: String, until: String): String {
        // /proc/uptime and elapsedRealtime both include suspend. Compare whole
        // centiseconds immediately before sleep, even if su started very late.
        // Shell builtins avoid two more grep processes on this critical path.
        return "now=\$($POWER); " +
            "case \"\$now\" in *\"mLastWakeTime=$wake \"*) " +
            "case \"\$now\" in *\"lastUserActivityTime=$last \"*) " +
            "read -r up rest < /proc/uptime && " +
            "[ \"\${up%.*}\${up#*.}\" -lt $until ] && cmd power sleep ;; " +
            "*) printf '$CHANGED\\n%s\\n' \"\$now\" ;; esac ;; " +
            "*) false ;; esac"
    }
}

/** Short, fixed commands only. Read the shell's completion line directly.
 * Android's timed Process.waitFor can sleep long past the actual command. */
internal object DisplayShell {
    private const val DONE = "__AIRCALL_DISPLAY_DONE__"
    private const val FAILED = "__AIRCALL_DISPLAY_FAILED__"
    fun script(command: String) = "{\n$command\n} && printf '\\n$DONE\\n' || printf '\\n$FAILED\\n'"

    // One bounded exchange, with no ability to accept shell commands from
    // the pipe. Keep the same su process for the final sample and sleep.
    fun preparedScript(): String {
        val evidence = TelecomWake.FAST.replace("\$(pidof system_server)", "\$systemPid")
        val confirm = "read -r -t 1 wake last until || exit 1; " +
            "for v in \"\$wake\" \"\$last\" \"\$until\"; do " +
            "case \"\$v\" in ''|*[!0-9]*) exit 1 ;; esac; done; " +
            TelecomWake.guardedSleep("\$wake", "\$last", "\$until")
        return "systemPid=\$(pidof system_server) || exit 1; " +
            "read -r -t 2 request && [ \"\$request\" = sample ] || exit 1; " +
            script(evidence) + "\n" + script(confirm)
    }

    fun exchange(process: Process, request: String, deadline: Long): String? = runCatching {
        process.outputStream.apply {
            write((request + "\n").toByteArray())
            flush()
        }
        read(process, deadline, SystemClock::elapsedRealtime)
    }.getOrNull()

    fun close(process: Process) {
        if (process.isAlive) process.destroyForcibly()
        runCatching { process.inputStream.close() }
        runCatching { process.errorStream.close() }
        runCatching { process.outputStream.close() }
    }

    fun read(process: Process, deadline: Long, now: () -> Long): String? {
        val buffer = ByteArray(4096)
        var size = 0
        val input = process.inputStream
        while (now() < deadline && size < buffer.size) {
            val available = input.available()
            if (available == 0) {
                if (!process.isAlive && input.available() == 0) return null
                Thread.sleep(2)
                continue
            }
            val n = input.read(buffer, size, minOf(available, buffer.size - size))
            if (n <= 0) return null
            size += n
            if (buffer[size - 1] != '\n'.code.toByte()) continue
            val text = String(buffer, 0, size, Charsets.UTF_8)
            if (text.endsWith("\n$FAILED\n")) return null
            if (text.endsWith("\n$DONE\n")) return text.removeSuffix("\n$DONE\n")
        }
        return null
    }
}

internal class TelecomDisplayGuard(private val context: Context, private val settings: QuietGatewaySettings) {
    private val watch = CallDisplayWatch()
    @Volatile var accessReady: Boolean? = null
        private set

    // Start su off the Telecom and audio threads while the operation is still
    // being prepared. The helper exits by itself if the operation is cancelled.
    private class Pending(val id: String, val answer: Boolean) {
        @Volatile var closed = false
        val process = java.util.concurrent.CompletableFuture<Process?>()
        fun close() {
            closed = true
            process.thenAccept { it?.let(DisplayShell::close) }
        }
    }
    private val pending = java.util.concurrent.atomic.AtomicReference<Pending?>()

    fun prepare(callId: String, answer: Boolean) {
        if (!settings.enabled || !settings.hasCallVibration || !watch.owns(callId)) return
        val existing = pending.get()
        if (existing?.id == callId && existing.answer == answer) return
        val next = Pending(callId, answer)
        pending.getAndSet(next)?.close()
        thread(name = "AirCall-DisplayPrepare", isDaemon = true) {
            val process = runCatching {
                if (next.closed) return@runCatching null
                ProcessBuilder("su", "-c", DisplayShell.preparedScript()).start()
            }.getOrNull()
            next.process.complete(process)
        }
    }

    private fun take(callId: String, answer: Boolean): Pending? {
        val slot = pending.get() ?: return null
        if (slot.id != callId || slot.answer != answer) return null
        return slot.takeIf { pending.compareAndSet(slot, null) }
    }

    fun checkAccess() {
        if (!settings.enabled || !settings.hasCallVibration) return
        val ready = runCatching {
            val data = root("id -u; " + TelecomWake.POWER).orEmpty()
            data.lineSequence().firstOrNull()?.trim() == "0" &&
                "mLastWakeTime=" in data && "lastUserActivityTime=" in data
        }.getOrDefault(false)
        accessReady = ready
        Log.i("AirCallDisplay", "Gateway root power check ready=$ready")
    }

    fun begin(callId: String, outbound: Boolean) {
        pending.getAndSet(null)?.close()
        watch.arm(callId.takeIf { settings.enabled && settings.hasCallVibration }, outbound)
    }

    fun cancel() {
        watch.arm(null)
        pending.getAndSet(null)?.close()
    }

    fun waitingCallEnded(activeId: String) {
        val token = watch.waiting(activeId) ?: return
        // ColorOS may still post its delayed call-waiting wake after the second
        // call has been rejected. Never require ending the first call.
        restore(token, "waiting", null) { BridgeInCallService.isOnlyRemoteCall(activeId) }
    }

    fun answered(callId: String, owns: () -> Boolean) {
        val token = watch.answer(callId) ?: return
        restore(token, "answer", take(callId, true)) {
            owns() && BridgeInCallService.isOnlyRemoteCall(callId)
        }
    }

    fun removed(callId: String, idle: () -> Boolean) {
        val token = watch.remove(callId) ?: return
        take(callId, true)?.close()
        restore(token, "removed", take(callId, false)) {
            idle() && !BridgeInCallService.hasActiveCalls() &&
                !context.getSystemService(TelecomManager::class.java).isInCall
        }
    }

    private fun restore(token: Long, edge: String, prepared: Pending?, eligible: () -> Boolean) {
        val event = System.currentTimeMillis()
        val start = SystemClock.elapsedRealtime()
        thread(name = "AirCall-DisplayRestore", isDaemon = true) {
            fun elapsed() = SystemClock.elapsedRealtime() - start
            fun skipped(reason: String) {
                Log.i("AirCallDisplay", "Skipped display restore edge=$edge reason=$reason elapsedMs=${elapsed()}")
            }
            val power = context.getSystemService(PowerManager::class.java)
            fun check() = when {
                !watch.current(token) || !settings.enabled -> TelecomWake.Check.CANCELLED
                elapsed() > TelecomWake.WINDOW_MS -> TelecomWake.Check.EXPIRED
                BridgeInCallService.hasPendingOutboundCall() -> TelecomWake.Check.NEW_CALL
                !context.getSystemService(KeyguardManager::class.java).isKeyguardLocked -> TelecomWake.Check.UNLOCKED
                !eligible() -> TelecomWake.Check.DRAINING
                !power.isInteractive -> TelecomWake.Check.SCREEN_OFF
                else -> TelecomWake.Check.READY
            }

            try {
                var warmed = prepared
                // Wake and Telecom callbacks can arrive in either order. The
                // answer runs independently of the blocking modem initialization.
                val attempts = longArrayOf(0, 10, 25, 45, 75, 120, 180, 350, 700, 1_200)
                for (at in attempts) {
                    Thread.sleep((at - elapsed()).coerceAtLeast(0))
                    var state = check()
                    var retry: TelecomWake.Sample? = null
                    while (state == TelecomWake.Check.READY) {
                        val session = warmed?.let {
                            runCatching { it.process.get(150, java.util.concurrent.TimeUnit.MILLISECONDS) }.getOrNull()
                        }
                        warmed = null
                        val quick = session?.let {
                            DisplayShell.exchange(it, "sample", SystemClock.elapsedRealtime() + 450)
                        }?.takeIf { "Waking up from " in it && "onWakeFullnessChanged:" in it }
                        val fast = quick ?: root(TelecomWake.FAST, TelecomWake.WINDOW_MS - elapsed()).orEmpty()
                        val evidence = if (fast.contains("Waking up from ") || fast.contains("onWakeFullnessChanged:")) {
                            fast
                        } else root(TelecomWake.EVIDENCE, TelecomWake.WINDOW_MS - elapsed())
                            ?: return@thread skipped("NO_EVIDENCE")
                        state = TelecomWake.inspect(evidence, event, System.currentTimeMillis(), SystemClock.uptimeMillis())
                        if (state != TelecomWake.Check.READY) {
                            if (retry != null) return@thread skipped(state.name)
                            break
                        }
                        val sample = TelecomWake.sample(evidence) ?: return@thread skipped("NO_POWER")
                        if (retry != null && sample != retry) return@thread skipped("CHANGED_AGAIN")
                        val finalState = check()
                        if (finalState != TelecomWake.Check.READY) return@thread skipped(finalState.name)
                        val age = SystemClock.uptimeMillis() - sample.wake
                        val budget = TelecomWake.WINDOW_MS - maxOf(elapsed(), age)
                        if (budget <= 0) return@thread skipped("EXPIRED")
                        val deadline = SystemClock.elapsedRealtime() + minOf(budget, 1_400L)
                        val result = if (quick != null) {
                            DisplayShell.exchange(session, "${sample.wake} ${sample.last} ${deadline / 10}", deadline)
                        } else root(TelecomWake.sleepCommand(sample, deadline), budget)
                        // Never retry an unconfirmed sleep: it may already have executed.
                        if (result == null) return@thread skipped("CHANGED_OR_DENIED")
                        if (result.startsWith(TelecomWake.CHANGED)) {
                            // ColorOS can post its userActivity after wakeUp. Require
                            // a fresh attribution and the same updated timestamps once.
                            val next = TelecomWake.sample(result)
                            if (retry != null || next == null || !sample.delayedActivity(next))
                                return@thread skipped("USER_ACTIVITY")
                            retry = next
                            state = check()
                            if (state != TelecomWake.Check.READY) return@thread skipped(state.name)
                            continue
                        }
                        val requested = elapsed()
                        for (i in 1..10) {
                            if (!power.isInteractive || !watch.current(token)) break
                            Thread.sleep(20)
                        }
                        Log.i("AirCallDisplay", "Telecom wake edge=$edge requestMs=$requested " +
                            "prepared=${quick != null} rechecked=${retry != null} interactive=${power.isInteractive} elapsedMs=${elapsed()}")
                        return@thread
                    }
                    if (!state.retry || at == attempts.last()) return@thread skipped(state.name)
                }
            } catch (_: Exception) {
                skipped("CHECK_FAILED")
            } finally {
                prepared?.close()
            }
        }
    }

    private fun root(command: String, budgetMs: Long = 1_400): String? {
        if (budgetMs <= 0) return null
        val deadline = SystemClock.elapsedRealtime() + minOf(1_400L, budgetMs)
        val process = ProcessBuilder("su", "-c", DisplayShell.script(command)).start()
        return try {
            DisplayShell.read(process, deadline, SystemClock::elapsedRealtime)
        } finally {
            DisplayShell.close(process)
        }
    }
}
