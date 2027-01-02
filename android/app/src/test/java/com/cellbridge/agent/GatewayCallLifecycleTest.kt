package com.cellbridge.agent

import com.cellbridge.agent.audio.CellularPhase
import com.cellbridge.agent.audio.HandsetSession
import com.cellbridge.agent.audio.RedirectRecovery
import com.cellbridge.agent.audio.RedirectRecovery.Action
import com.cellbridge.agent.proto.v1.CallInboundRinging
import com.cellbridge.agent.service.CurrentRingingOffer
import com.cellbridge.agent.telecom.BridgeInCallService
import com.cellbridge.agent.telecom.IncomingDispatch
import com.cellbridge.agent.telecom.TelecomOwnership
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GatewayCallLifecycleTest {
    @After
    fun cleanUp() = BridgeInCallService.clearPendingOutboundCall()

    @Test
    fun coldStartDispatchesOnlyTheStillRingingCallOnce() {
        val current = IncomingDispatch()
        val ended = IncomingDispatch()
        current.deliver(true, null)
        ended.deliver(true, null)
        var deliveries = 0
        repeat(2) {
            current.deliver(true) { deliveries++ }
            ended.deliver(false) { error("already ended") }
        }
        assertEquals(1, deliveries)
    }

    @Test
    fun onlyExplicitlyUnsentRingingIsRetriedAndSuccessIsFinal() {
        var online = false
        val attempts = mutableListOf<String>()
        val offers = CurrentRingingOffer({ true }) {
            attempts += it.callId
            online
        }
        offers.submit(CallInboundRinging.newBuilder().setCallId("cold").build())
        offers.clear("other")
        online = true
        repeat(3) { offers.reconnected() }
        repeat(2) { offers.submit(CallInboundRinging.newBuilder().setCallId("warm").build()) }
        repeat(3) { offers.reconnected() }
        assertEquals(listOf("cold", "cold", "warm"), attempts)
    }

    @Test
    fun cancelledOrLocallyAnsweredOfferIsNeverDeliveredOnReconnect() {
        var current = "cancelled"
        var attempts = 0
        val offers = CurrentRingingOffer({ it == current }) { attempts++; false }
        offers.submit(CallInboundRinging.newBuilder().setCallId(current).build())
        offers.clear(current)
        offers.reconnected()
        current = "answered"
        offers.submit(CallInboundRinging.newBuilder().setCallId(current).build())
        current = "next"
        offers.reconnected()
        assertEquals(2, attempts)
    }

    @Test
    fun pendingOrUnconfirmedDialKeepsProtectionAfterServiceStop() {
        val session = HandsetSession()
        assertTrue(session.begin("dial"))
        assertTrue(BridgeInCallService.registerPendingOutboundCall("dial", "10010"))
        val owner = BridgeInCallService.ownership("dial")
        assertTrue(owner.deferMute(dedicated = false))
        assertFalse(BridgeInCallService.ownership("other").deferMute(dedicated = true))
        assertTrue(session.defer("dial"))
        assertFalse(session.release())
        assertFalse(BridgeInCallService.retireIfIdle("dial", false))
        assertFalse(BridgeInCallService.hasPendingOutboundCall(System.currentTimeMillis() + 20_000L))
        assertFalse(BridgeInCallService.retireIfIdle("dial", true))
        assertFalse(BridgeInCallService.retireIfIdle("dial", null))
        assertFalse(session.begin("next"))
        assertTrue(BridgeInCallService.retireIfIdle("dial", false))
        assertTrue(session.release("dial"))
        assertTrue(session.begin("next"))
        assertFalse(session.release("dial"))
    }

    @Test
    fun trackedRemoteCallRequiresConfirmedDisconnectAndIdleBeforeFallbackCleanup() {
        val remote = TelecomOwnership(pending = false, tracked = true, remote = true)
        assertTrue(remote.deferMute(dedicated = false))
        assertFalse(remote.canRetire(inCall = false, disconnected = false))
        assertFalse(remote.canRetire(inCall = true, disconnected = true))
        assertFalse(remote.canRetire(inCall = null, disconnected = true))
        assertTrue(remote.canRetire(inCall = false, disconnected = true))
        val local = remote.copy(remote = false)
        assertFalse(local.deferMute(dedicated = false))
        assertTrue(local.deferMute(dedicated = true))
    }

    @Test
    fun replacementRedirectIsStillMonitoredWithoutLoopingOnSilenceOrHold() {
        val recovery = RedirectRecovery()
        assertEquals(Action.SWITCH, recovery.decide(CellularPhase.RINGING, hardFailure = false))
        assertEquals(Action.WAIT, recovery.decide(CellularPhase.RINGING, hardFailure = false))
        assertEquals(Action.WAIT, recovery.decide(CellularPhase.HELD, hardFailure = true))
        assertEquals(Action.SWITCH, recovery.decide(CellularPhase.ACTIVE, hardFailure = true))
        assertEquals(Action.WAIT, recovery.decide(CellularPhase.ACTIVE, hardFailure = false))
        assertEquals(Action.FAIL, recovery.decide(CellularPhase.ACTIVE, hardFailure = true))
        assertEquals(Action.WAIT, recovery.decide(CellularPhase.ENDED, hardFailure = true))
    }
}
