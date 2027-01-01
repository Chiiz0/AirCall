package com.cellbridge.agent

import com.cellbridge.agent.config.RelayNodeDisplay
import org.junit.Assert.assertEquals
import org.junit.Test

class RelayNodeDisplayTest {
    @Test
    fun knownAddressesIdentifyRegionsRegardlessOfInputOrder() {
        for (host in listOf("aircall.ezcnet.com", "47.57.245.116")) {
            val node = RelayNodeDisplay("wss://$host:9443/ws?role=android&device_id=example")
            assertEquals("International WebSocket URL", node.inputLabel(1))
            assertEquals("International · $host:9443", node.summary())
        }
        for (host in listOf("AIRCALL.INFINIMESH.CLOUD", "118.31.119.174")) {
            val node = RelayNodeDisplay("$host:8443")
            assertEquals("Mainland China WebSocket URL", node.inputLabel(2))
            assertEquals("Mainland China · ${host.lowercase()}:8443", node.summary())
        }
    }

    @Test
    fun recognizedHealthMarkersTakePrecedenceWithoutEchoingRawNodeIds() {
        val response = """{"active_calls":0,"node_id":"domestic","node_region":" HK ","peer_connected":true}"""
        assertEquals("International · 118.31.119.174:8443 (9ms)",
            RelayNodeDisplay("118.31.119.174", response).summary(9))
        assertEquals("Mainland China · relay.example:8443",
            RelayNodeDisplay("relay.example", """{"node_id":"cn"}""").summary())
    }

    @Test
    fun unknownAddressesUseNumbersAndOnlyShowTheHostAndPort() {
        val node = RelayNodeDisplay("wss://aircall.ezcnet.com.example:9443/ws?device_id=private",
            """{"node_id":"primary","node_region":"secondary","peer_region":"cn"}""")
        assertEquals("Node 1 WebSocket URL", node.inputLabel(1))
        assertEquals("aircall.ezcnet.com.example:9443 (32ms)", node.summary(32))
        assertEquals("Node 2 WebSocket URL", RelayNodeDisplay("").inputLabel(2))
    }
}
