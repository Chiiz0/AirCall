package com.cellbridge.agent

import android.telecom.Call
import android.telecom.VideoProfile
import com.cellbridge.agent.telecom.BackgroundAnswer
import com.cellbridge.agent.telecom.BackgroundAnswer.Check
import org.junit.Assert.*
import org.junit.Test

class BackgroundAnswerTest {
    @Test fun onlyOneSupportedRingingVoiceCallCanEnterProcessing() {
        fun allowed(supported: Boolean = true, only: Boolean = true,
                    video: Int = VideoProfile.STATE_AUDIO_ONLY, state: Int = Call.STATE_RINGING) =
            BackgroundAnswer.eligible(supported, only, video, state)
        assertTrue(allowed())
        assertFalse(allowed(supported = false))
        assertFalse(allowed(only = false))
        assertFalse(allowed(video = VideoProfile.STATE_BIDIRECTIONAL))
        for (state in listOf(Call.STATE_ACTIVE, Call.STATE_AUDIO_PROCESSING,
                Call.STATE_SIMULATED_RINGING, Call.STATE_DISCONNECTING)) {
            assertFalse(allowed(state = state))
        }
    }

    @Test fun promotesOnlyAfterMuteAndDoesNotReactToDuplicateCallbacksOrAnActiveCall() {
        val answer = BackgroundAnswer()
        var state = Call.STATE_RINGING
        val events = mutableListOf<String>()
        fun advance(check: Check) = answer.advance(check, { state },
            { events.add("muted") }) { events.add("exit") }
        assertTrue(advance(Check.STATE_CHANGED))
        assertTrue(events.isEmpty())
        state = Call.STATE_AUDIO_PROCESSING
        repeat(3) { assertTrue(advance(Check.STATE_CHANGED)) }
        state = Call.STATE_ACTIVE
        assertTrue(advance(Check.EXIT_CHECK))
        assertTrue(advance(Check.EXIT_DEADLINE))
        assertEquals(listOf("muted", "exit"), events)
    }

    @Test fun verifiesOnlyTheSameStillProcessingCallWithoutASecondPickup() {
        val answer = BackgroundAnswer()
        var promotions = 0
        fun advance(check: Check) = answer.advance(check, { Call.STATE_AUDIO_PROCESSING },
            { true }) { promotions++ }
        assertTrue(advance(Check.STATE_CHANGED))
        assertTrue(advance(Check.EXIT_CHECK))
        assertTrue(advance(Check.STATE_CHANGED))
        assertFalse(advance(Check.EXIT_DEADLINE))
        assertEquals(2, promotions)
        val lostCallback = BackgroundAnswer()
        assertTrue(lostCallback.advance(Check.PICKUP_CHECK, { Call.STATE_AUDIO_PROCESSING }, { true }) { promotions++ })
        assertEquals(3, promotions)
    }

    @Test fun slowPickupStartsItsOwnPromotionWindow() {
        val answer = BackgroundAnswer()
        var state = Call.STATE_RINGING
        var exits = 0
        var timers = 0
        fun advance(check: Check) = answer.advance(check, { state }, { true }, { timers++ }) { exits++ }
        assertTrue(advance(Check.PICKUP_CHECK))
        assertEquals(0, exits)
        state = Call.STATE_AUDIO_PROCESSING
        assertTrue(advance(Check.PICKUP_DEADLINE))
        assertTrue(advance(Check.STATE_CHANGED))
        assertEquals(1, exits)
        assertTrue(advance(Check.EXIT_CHECK))
        assertEquals(2, exits)
        assertEquals(1, timers)
        state = Call.STATE_ACTIVE
        assertTrue(advance(Check.EXIT_DEADLINE))
    }

    @Test fun removalOrActiveTransitionDuringMuteRecheckCannotPromoteStaleCall() {
        for (end in listOf(null, Call.STATE_ACTIVE, Call.STATE_HOLDING, Call.STATE_DISCONNECTING, Call.STATE_DISCONNECTED)) {
            var state: Int? = Call.STATE_AUDIO_PROCESSING
            var exits = 0
            val answer = BackgroundAnswer()
            assertTrue(answer.advance(Check.STATE_CHANGED, { state }, { state = end; true }) { exits++ })
            assertTrue(answer.advance(Check.EXIT_DEADLINE, { state }, { false }) { exits++ })
            assertEquals(0, exits)
        }
    }

    @Test fun ignoredPickupMuteFailureOrExitFailureCannotLeaveASilentConnectedCall() {
        var exits = 0
        fun step(state: Int, check: Check = Check.STATE_CHANGED, muted: Boolean = true) =
            BackgroundAnswer().advance(check, { state }, { muted }) { exits++; error("binder failed") }
        assertFalse(step(Call.STATE_RINGING, Check.PICKUP_DEADLINE))
        assertFalse(step(Call.STATE_SIMULATED_RINGING))
        assertFalse(step(Call.STATE_AUDIO_PROCESSING, muted = false))
        assertEquals(0, exits)
        assertFalse(step(Call.STATE_AUDIO_PROCESSING))
        assertEquals(1, exits)
    }
}
