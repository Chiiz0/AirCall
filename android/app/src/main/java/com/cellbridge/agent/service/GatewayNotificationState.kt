package com.cellbridge.agent.service

/**
 * Telecom and signaling can report the same state concurrently. Publish once per actual change.
 * A rejected call promotion leaves the already active, idle foreground service intact. Never
 * cache a failed request as successful, so the next call event can retry.
 */
internal class GatewayNotificationState(private var text: String) {
    private var inCall: Boolean? = null

    @Synchronized
    fun promote(requested: Boolean, publish: (Boolean, String) -> Unit): Result<Unit> = runCatching {
        if (requested != inCall) {
            publish(requested, text)
            inCall = requested
        }
    }

    @Synchronized
    fun update(status: String, publish: (String) -> Unit): Result<Unit> = runCatching {
        if (text != status) {
            publish(status)
            text = status
        }
    }
}
