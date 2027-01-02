package com.cellbridge.agent

import android.telecom.Call
import com.cellbridge.agent.service.CallDisplayWatch
import com.cellbridge.agent.service.DisplayShell
import com.cellbridge.agent.service.TelecomWake
import com.cellbridge.agent.telecom.DisconnectNotification
import org.junit.Assert.*
import org.junit.Test

class GatewayDisplayTest {
    private fun eligible(
        state: Int = Call.STATE_RINGING, version: Long = 16023001L,
        properties: Int = 0, keys: Set<String> = emptySet(), dedicated: Boolean = true
    ) = DisconnectNotification.eligible(version, state, properties, keys, dedicated)

    @Test fun preventsAtRingingIncludingMissedOrRejectedAndBeforeOutboundConnect() {
        for (state in listOf(Call.STATE_RINGING, Call.STATE_DIALING, Call.STATE_CONNECTING,
                Call.STATE_ACTIVE, Call.STATE_HOLDING)) assertTrue(eligible(state))
        assertFalse(eligible(Call.STATE_DISCONNECTING))
        assertFalse(eligible(Call.STATE_DISCONNECTED))
        assertFalse(eligible(Call.STATE_NEW))
        assertFalse(eligible(dedicated = false))
        assertFalse(eligible(version = 16023002L))
    }

    @Test fun specialCallPropertiesAndAccountPrivacyArePreserved() {
        for (flag in listOf(Call.Details.PROPERTY_EMERGENCY_CALLBACK_MODE,
                Call.Details.PROPERTY_NETWORK_IDENTIFIED_EMERGENCY_CALL, Call.Details.PROPERTY_IS_EXTERNAL_CALL,
                Call.Details.PROPERTY_SELF_MANAGED, Call.Details.PROPERTY_CONFERENCE)) {
            assertFalse(eligible(properties = flag or Call.Details.PROPERTY_WIFI))
        }
        for (key in listOf("android.telecom.extra.REMOTE_PHONE_ACCOUNT_HANDLE",
                "android.telecom.extra.DO_NOT_LOG_CALL")) assertFalse(eligible(keys = setOf(key)))
        assertTrue(eligible(properties = Call.Details.PROPERTY_WIFI))
    }

    @Test fun waitingCallUsesTheCurrentOwnerWithoutConsumingItsAnswerOrRemoval() {
        val watch = CallDisplayWatch()
        watch.arm("active", outbound = false)
        assertNull(watch.waiting("other"))
        val token = requireNotNull(watch.waiting("active"))
        assertTrue(watch.current(token))
        assertNotNull(watch.answer("active"))
        assertNotNull(watch.remove("active"))
        assertFalse(watch.current(token))
        assertNull(watch.waiting("active"))
    }

    @Test fun preparedCheckNeedsASecondApprovalWithMatchingUptimeAndActivity() {
        val power = "mLastWakeTime=77100148 (100 ms ago)\nlastUserActivityTime=77100290 (12 ms ago)"
        val fixture = DisplayShell.preparedScript()
            .replace("pidof system_server", "echo 3128")
            .replace(TelecomWake.FAST.replace("\$(pidof system_server)", "\$systemPid"), "echo '$power'")
            .replace("dumpsys power", "echo '$power'")
            .replace("read -r up rest < /proc/uptime", "up=123.45")
            .replace("cmd power sleep", "echo would_sleep")
        fun responds(input: String): Boolean {
            val process = ProcessBuilder("/bin/bash", "-c", fixture).start()
            process.outputStream.bufferedWriter().use { it.write(input) }
            val output = process.inputStream.bufferedReader().use { it.readText() }
            process.waitFor()
            return output.lines().contains("would_sleep")
        }
        assertTrue(responds("sample\n77100148 77100290 12346\n"))
        for (response in listOf("", "77100148 77100289 12346", "77100147 77100290 12346",
                "77100148 77100290 12345", "77100148 77100290 12346; echo would_sleep", "* * 12346")) {
            assertFalse(responds("sample\n$response\n"))
        }
    }
}
