package com.cellbridge.agent.service

/** Updated on the same FIFO as Telecom events and incoming relay commands. */
internal class BridgeCallHistory(private val capacity: Int = 128) {
    private val ended = LinkedHashSet<String>()
    private var answerRequest: Any? = null

    @Volatile
    var activeId: String? = null
        private set

    fun owns(id: String): Boolean = id.isNotBlank() && activeId == id
    fun isEnded(id: String): Boolean = id in ended
    fun acceptsIce(id: String): Boolean = id.isNotBlank() && !isEnded(id)
    fun isNew(id: String): Boolean = acceptsIce(id) && !owns(id)

    fun begin(id: String): Boolean {
        if (activeId != null || !isNew(id)) return false
        activeId = id
        return true
    }

    /**
     * HAL setup can block. Yield to already queued hangups before asking Telecom to
     * answer, and keep the reservation until end() even if Telecom still says RINGING.
     */
    fun requestAnswer(
        id: String,
        ringing: (String) -> Boolean,
        prepare: (String) -> Boolean,
        enqueue: (() -> Unit) -> Unit,
        recheck: (String) -> Boolean,
        submit: (String) -> Boolean,
        failed: (String, String) -> Unit
    ) {
        if (!owns(id) || answerRequest != null || !ringing(id)) return
        val request = Any()
        answerRequest = request
        fun pending() = answerRequest === request && owns(id) && ringing(id)
        val prepared = runCatching { prepare(id) }.getOrDefault(false)
        enqueue {
            if (!pending()) return@enqueue
            val error = when {
                !prepared -> "Unable to prepare incoming call audio"
                !runCatching { recheck(id) }.getOrDefault(false) -> "Incoming call audio protection failed"
                !pending() -> return@enqueue
                !runCatching { submit(id) }.getOrDefault(false) -> "Telecom could not answer the incoming call"
                else -> return@enqueue
            }
            // A local answer or removal during setup is handled by its own Telecom event.
            if (pending()) failed(id, error)
        }
    }

    /** Remember even a cancellation delivered before its dial. Only the owner may close media. */
    fun end(id: String): Boolean {
        if (id.isBlank()) return false
        if (ended.add(id) && ended.size > capacity) ended.remove(ended.first())
        if (!owns(id)) return false
        answerRequest = null
        activeId = null
        return true
    }
}
