package com.cellbridge.agent.config

import java.net.URI

/** Pairing order is unrelated to geography. Never display arbitrary server IDs or URL queries. */
internal class RelayNodeDisplay(endpoint: String, healthBody: String = "") {
    private val address = runCatching { URI(GatewayConfig.normalizeEnrollServerBaseUrl(endpoint)) }.getOrNull()
    private val host = address?.host?.lowercase()?.trimEnd('.').orEmpty()
    private val health = ProvisionJsonParser.parseFlatStringObject(healthBody.trim())
    private val region = regionName(health?.get("node_region")) ?: regionName(health?.get("node_id"))
        ?: when (host) {
            "aircall.infinimesh.cloud", "118.31.119.174" -> "Mainland China"
            "aircall.ezcnet.com", "47.57.245.116" -> "International"
            else -> null
        }

    fun inputLabel(index: Int): String = "${region ?: "Node $index"} WebSocket URL"

    fun summary(rttMs: Long? = null): String = buildString {
        if (region != null) append("$region · ")
        append(host.ifEmpty { "Relay" })
        if (host.isNotEmpty() && address != null && address.port >= 0) append(":${address.port}")
        if (rttMs != null) append(" (${rttMs}ms)")
    }

    private fun regionName(marker: String?): String? = when (marker?.trim()?.lowercase()) {
        "cn", "china", "domestic" -> "Mainland China"
        "global", "intl", "international", "overseas", "hk", "sg", "my", "us" -> "International"
        else -> null
    }
}
