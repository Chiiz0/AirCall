package com.cellbridge.agent.sms

import java.security.MessageDigest
import java.util.LinkedHashMap

/**
 * Thread-safe 5-second window deduplicator across BroadcastReceiver and ContentObserver sources.
 * Keyed on [normalizedSender, sha256(body), 5s_window_bucket] with adjacent bucket check.
 */
class SmsDeduplicator(private val maxEntries: Int = 512) {

    private val seenKeys = object : LinkedHashMap<String, Long>(maxEntries, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?): Boolean {
            return size > maxEntries
        }
    }

    /**
     * Returns true if this SMS is NEW and should be dispatched; false if already seen within ~5s.
     */
    @Synchronized
    fun shouldAccept(sender: String, body: String, timestampMs: Long): Boolean {
        val normSender = normalizeSender(sender)
        val bodyHash = sha256Hex(body)
        val bucket = timestampMs / WINDOW_MS

        // Check exact bucket and +/- 1 bucket if within 5000ms distance
        for (candidateBucket in (bucket - 1)..(bucket + 1)) {
            val key = "$normSender|$bodyHash|$candidateBucket"
            val prevTs = seenKeys[key]
            if (prevTs != null && kotlin.math.abs(timestampMs - prevTs) <= WINDOW_MS) {
                return false
            }
        }

        val canonicalKey = "$normSender|$bodyHash|$bucket"
        seenKeys[canonicalKey] = timestampMs
        return true
    }

    private fun normalizeSender(raw: String): String {
        val digitsAndPlus = raw.trim().filter { it.isDigit() || it == '+' }
        return digitsAndPlus.removePrefix("+86").ifEmpty { raw.trim() }
    }

    private fun sha256Hex(text: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            sb.append(((b.toInt() shr 4) and 0xF).toString(16))
            sb.append((b.toInt() and 0xF).toString(16))
        }
        return sb.toString()
    }

    companion object {
        const val WINDOW_MS = 5000L
    }
}
