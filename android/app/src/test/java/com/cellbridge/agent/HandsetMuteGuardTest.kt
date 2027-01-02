package com.cellbridge.agent

import com.cellbridge.agent.audio.CallRoutePolicy
import com.cellbridge.agent.audio.HandsetControls
import com.cellbridge.agent.audio.HandsetMute
import com.cellbridge.agent.audio.HandsetSession
import com.cellbridge.agent.audio.OplusVoiceRx
import org.junit.Assert.*
import org.junit.Test

class HandsetMuteGuardTest {
    private class Fake(var voice: Boolean = false, var mic: Boolean = false) : HandsetControls {
        var rx = false
        var refuseRx = false
        override var receiverMuted: Boolean
            get() = rx
            set(value) { if (!refuseRx) rx = value }
        var ignoreVoice = false
        var denyMic = false
        var writes = 0
        override var voiceMuted: Boolean
            get() = voice
            set(value) {
                writes++
                if (!ignoreVoice) voice = value
            }
        override var micMuted: Boolean
            get() = mic
            set(value) {
                writes++
                check(!denyMic)
                mic = value
            }
    }

    @Test fun voiceStreamMuteAloneIsInsufficientAndReceiverMustSurviveTelecomReset() {
        val actual = Fake(voice = true, mic = true)
        var marker = 0
        val guard = HandsetMute(actual) { marker = it }
        actual.refuseRx = true
        assertFalse(guard.enforce())
        actual.refuseRx = false
        assertTrue(guard.enforce())
        assertTrue(actual.rx)
        actual.voice = false
        assertTrue(actual.rx)
        assertTrue(guard.enforce())
        actual.rx = false
        assertTrue(guard.enforce())
        assertTrue(actual.rx)
        assertTrue(HandsetMute(actual, marker) { marker = it }.release())
        assertTrue(actual.voice && actual.mic && !actual.rx)
        assertEquals(0, marker)
        actual.rx = true
        assertTrue(HandsetMute(actual) {}.run { enforce() && release() })
        assertTrue(actual.rx)
    }

    @Test fun verifiedColorOSReceiverGateHasAsymmetricReadAndWriteValues() {
        assertEquals("OPLUS_VC_DOWNLINK_MUTE_MODE=1", OplusVoiceRx.command(true))
        assertEquals("OPLUS_VC_DOWNLINK_MUTE_MODE=0", OplusVoiceRx.command(false))
        assertTrue(OplusVoiceRx.parse("OPLUS_GET_VC_DOWNLINK_MUTE_STATE=enable"))
        assertFalse(OplusVoiceRx.parse("OPLUS_GET_VC_DOWNLINK_MUTE_STATE=disable;"))
        listOf("", "enable", "other=enable", "OPLUS_GET_VC_DOWNLINK_MUTE_STATE=1").forEach {
            assertTrue(runCatching { OplusVoiceRx.parse(it) }.isFailure)
        }
    }

    @Test fun onePlusProtectsEvenWhenModeFiveReceivesSpeech() {
        assertTrue(CallRoutePolicy.protectRedirect("PHB110"))
        assertTrue(CallRoutePolicy.protectRedirect("phb110"))
        assertFalse(CallRoutePolicy.protectRedirect("Pixel 9"))
    }

    @Test fun restoreExactlyTheOriginalStateAfterAnswerHoldResumeAndRouteSwitches() {
        for (voice in listOf(true, false)) for (mic in listOf(true, false)) {
            val actual = Fake(voice, mic)
            var marker = 0
            val guard = HandsetMute(actual, marker) { marker = it }
            assertTrue(guard.enforce())
            assertTrue(actual.voice && actual.mic)
            val initialWrites = actual.writes
            repeat(30) { assertTrue(guard.enforce()) }
            assertEquals(initialWrites, actual.writes)
            repeat(3) {
                actual.voice = false
                actual.mic = false
                assertTrue(guard.enforce())
                assertTrue(actual.voice && actual.mic)
            }
            assertTrue(guard.release())
            assertEquals(voice, actual.voice)
            assertEquals(mic, actual.mic)
            assertEquals(0, marker)
            val finalWrites = actual.writes
            assertTrue(guard.release())
            assertEquals(finalWrites, actual.writes)
        }
    }

    @Test fun silentRejectionOrExceptionNeverCountsAsIsolation() {
        val actual = Fake()
        val guard = HandsetMute(actual) {}
        actual.ignoreVoice = true
        assertFalse(guard.enforce())
        assertTrue(actual.mic)
        assertTrue(guard.release())
        assertFalse(actual.mic)
        actual.ignoreVoice = false
        actual.denyMic = true
        assertFalse(guard.enforce())
        assertTrue(actual.voice)
        assertTrue(guard.release())
        assertFalse(actual.voice)
    }

    @Test fun recoveryRestoresOnlyUnmutedChannelsOwnedByTheInterruptedCall() {
        val actual = Fake(mic = true)
        var marker = 0
        fun newGuard() = HandsetMute(actual, marker) { marker = it }
        assertTrue(newGuard().enforce())
        assertTrue(actual.voice)
        assertTrue(newGuard().release())
        assertFalse(actual.voice)
        assertTrue(actual.mic)
        assertEquals(0, marker)
    }

    @Test fun partialRestoreKeepsOnlyTheFailedChannelForRetry() {
        val actual = Fake()
        var marker = 0
        val guard = HandsetMute(actual, marker) { marker = it }
        assertTrue(guard.enforce())
        actual.denyMic = true
        assertFalse(guard.release())
        assertFalse(actual.voice)
        actual.voice = true
        actual.denyMic = false
        val next = HandsetMute(actual, marker) { marker = it }
        assertTrue(next.enforce())
        assertTrue(next.release())
        assertTrue(actual.voice)
        assertFalse(actual.mic)
        assertEquals(0, marker)
    }

    @Test fun remoteHangupDoesNotRestoreBeforeTheOwnerIsRemoved() {
        val session = HandsetSession()
        assertFalse(session.begin(""))
        assertTrue(session.begin("incoming"))
        assertTrue(session.begin("incoming"))
        assertFalse(session.begin("waiting"))
        assertFalse(session.defer("waiting"))
        assertFalse(session.release("incoming"))
        assertTrue(session.defer("incoming"))
        assertFalse(session.release())
        assertFalse(session.begin("incoming"))
        assertFalse(session.begin("waiting"))
        assertFalse(session.release("waiting"))
        assertTrue(session.release("incoming"))
        assertNull(session.owner)
        assertTrue(session.begin("next"))
        assertFalse(session.release("incoming"))
        assertEquals("next", session.owner)
        assertTrue(session.release())
    }

    @Test fun cancelledOfferOrFailedDialRestoresImmediately() {
        val session = HandsetSession()
        assertTrue(session.begin("aborted"))
        assertTrue(session.release())
        assertFalse(session.defer("aborted"))
        assertTrue(session.begin("next"))
        assertFalse(session.draining)
    }
}
