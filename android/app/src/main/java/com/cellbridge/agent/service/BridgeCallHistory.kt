package com.cellbridge.agent.service

/** Updated on the same FIFO as Telecom events and incoming relay commands. */
internal class BridgeCallHistory(private val capacity: Int = 128) {
    private val ended = LinkedHashSet<String>()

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

    /** Remember even a cancellation delivered before its dial. Only the owner may close media. */
    fun end(id: String): Boolean {
        if (id.isBlank()) return false
        if (ended.add(id) && ended.size > capacity) ended.remove(ended.first())
        if (!owns(id)) return false
        activeId = null
        return true
    }
}
