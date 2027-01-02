package com.cellbridge.agent.signaling

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.util.Base64
import android.util.Log
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.config.RelayNodeDisplay
import com.cellbridge.agent.hardware.DeviceProfile
import com.cellbridge.agent.proto.v1.DeviceRole
import com.cellbridge.agent.proto.v1.Envelope
import com.cellbridge.agent.proto.v1.Heartbeat
import com.cellbridge.agent.proto.v1.SmsInbound
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import okhttp3.ConnectionSpec
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.TlsVersion
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.io.ByteArrayInputStream
import java.net.Socket
import java.security.KeyFactory
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorCompletionService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import kotlin.math.min
import kotlin.random.Random

/**
 * Resilient TLS 1.3 + mTLS Protobuf WebSocket client with exponential backoff,
 * instant network-callback wakeup, network-handoff ICE restart notification,
 * and Device-Protected durable un-acked inbound SMS replay store.
 */
class SignalingClient(
    private val context: Context,
    private val onEnvelopeReceived: (Envelope) -> Unit,
    private val onConnectionChanged: (Boolean) -> Unit,
    private val isCallActive: () -> Boolean = { false },
    private val onSmsAccepted: (SmsInbound, Long) -> Unit = { _, _ -> },
    private val onNetworkHandoff: (() -> Unit)? = null
) {

    private val config = GatewayConfig(context)
    private val storageContext: Context = context.createDeviceProtectedStorageContext() ?: context
    private val durableQueuePrefs = storageContext.getSharedPreferences(DURABLE_SMS_PREFS, Context.MODE_PRIVATE)
    private val connectivityManager = context.getSystemService(ConnectivityManager::class.java)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    // Single-threaded FIFO dispatcher so Telecom/WebRTC work never blocks OkHttp's raw WebSocket reader / pong handler
    private val inboundDispatchExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "CellBridge-WS-Dispatch").apply { isDaemon = true }
    }

    private val seqGen = AtomicLong(0L)
    private val lastReceivedServerSeq = AtomicLong(0L)
    private val lastServerMessageMs = AtomicLong(0L)
    private val lastRttMs = AtomicLong(-1L)
    private val started = AtomicBoolean(false)
    private val connected = AtomicBoolean(false)

    private val unackedInboundSms = ConcurrentHashMap<String, SmsInbound>()
    private val controlReplayBuffer = ControlFrameReplayBuffer()

    @Volatile
    private var activeWebSocket: WebSocket? = null

    @Volatile
    private var sharedHttpClient: OkHttpClient? = null

    @Volatile
    private var sharedClientSignature: String = ""

    @Volatile
    private var lastNetworkHandle: Long = 0L

    @Volatile
    var activeEndpointUrl: String = ""
        private set

    @Volatile
    var activeNodeSummary: String = ""
        private set

    private val raceExecutor = Executors.newCachedThreadPool { r ->
        Thread(r, "CellBridge-NodeRace").apply { isDaemon = true }
    }
    private val rrFallbackIndex = AtomicLong(0L)

    private var reconnectJob: Job? = null
    private var heartbeatJob: Job? = null
    private var retryAttempt = 0

    val isConnected: Boolean
        get() = connected.get()

    val currentRttMs: Long?
        get() = lastRttMs.get().takeIf { it >= 0L && connected.get() }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (!started.get()) return
            val handle = network.networkHandle
            val previous = lastNetworkHandle
            lastNetworkHandle = handle
            if (!connected.get()) {
                Log.i(TAG, "Network available; scheduling immediate WebSocket reconnect")
                retryAttempt = 0
                scheduleReconnect(0L)
            } else if (previous != 0L && previous != handle) {
                Log.i(TAG, "Active network route changed ($previous -> $handle); triggering ICE restart & regional node check")
                onNetworkHandoff?.invoke()
                sendEnvelope("ping") {
                    setHeartbeat(Heartbeat.newBuilder().setClientTimeMs(System.currentTimeMillis()).build())
                }
                reevaluateFasterRegionalNodeOnRouteChange()
            }
        }
    }

    // Serialize Telecom callbacks with remote dial/hangup. This also keeps HAL
    // mode changes and WebRTC teardown off the InCallService main thread.
    internal fun dispatchCallEvent(block: () -> Unit) {
        if (!started.get()) return
        try {
            inboundDispatchExecutor.execute {
                if (started.get()) runCatching(block)
                    .onFailure { Log.e(TAG, "Call event failed", it) }
            }
        } catch (e: java.util.concurrent.RejectedExecutionException) {
            if (started.get()) throw e
        }
    }

    fun start() {
        if (started.getAndSet(true)) return
        loadDurableUnackedSms()
        runCatching {
            // Monitor ONLY Android's active default route (e.g. Wi-Fi <-> Cellular handoff).
            // Using registerNetworkCallback(NET_CAPABILITY_INTERNET) fires falsely on Dual-SIM DSDS/IMS
            // sub-network bearer updates 1s into outgoing VoLTE calls, causing spurious mid-call ICE restarts!
            connectivityManager?.registerDefaultNetworkCallback(networkCallback)
        }
        scheduleReconnect(0L)
    }

    fun stop() {
        started.set(false)
        runCatching { connectivityManager?.unregisterNetworkCallback(networkCallback) }
        reconnectJob?.cancel()
        heartbeatJob?.cancel()
        val ws = activeWebSocket
        activeWebSocket = null
        ws?.close(1000, "Service stopping")
        shutdownClient(sharedHttpClient)
        sharedHttpClient = null
        sharedClientSignature = ""
        runCatching { inboundDispatchExecutor.shutdownNow() }
        runCatching { raceExecutor.shutdownNow() }
        updateConnected(false)
    }

    fun reconnectWithLatestConfig() {
        retryAttempt = 0
        val oldWs = activeWebSocket
        activeWebSocket = null
        oldWs?.close(1000, "Config updated")
        updateConnected(false)
        sharedClientSignature = ""
        scheduleReconnect(100L)
    }

    fun sendReliableInboundSms(sms: SmsInbound, localArrival: Long = 0L) {
        unackedInboundSms[sms.msgId] = sms
        persistUnackedSms(sms, localArrival)
        sendEnvelope("sms.inbound") {
            setSmsInbound(sms)
        }
    }

    private fun markInboundSmsAcked(msgId: String) {
        val sms = unackedInboundSms.remove(msgId) ?: return
        val arrival = durableQueuePrefs.getLong("arrival:$msgId", 0L)
        removePersistedUnackedSms(msgId)
        if (arrival > 0L) onSmsAccepted(sms, arrival)
    }

    /**
     * Immediately triggers reconnect if offline, or dispatches an application ping if idle > 15s
     * to detect half-open NAT zombie sockets before critical call/SMS signaling.
     */
    fun ensureConnectedOrProbe() {
        if (!started.get()) return
        if (!connected.get()) {
            retryAttempt = 0
            scheduleReconnect(0L)
            return
        }
        val idleMs = System.currentTimeMillis() - lastServerMessageMs.get()
        if (idleMs > 15_000L) {
            sendEnvelope("ping") {
                setHeartbeat(Heartbeat.newBuilder().setClientTimeMs(System.currentTimeMillis()).build())
            }
        }
    }

    fun sendEnvelope(type: String, block: Envelope.Builder.() -> Unit): Boolean {
        val env = buildOutboundEnvelope(type, block)
        val ws = activeWebSocket ?: return false
        if (!connected.get()) return false
        return ws.send(env.toByteArray().toByteString())
    }

    /**
     * Sends a critical control envelope (`call.hangup`, `call.state_changed`, `sms.send_result`,
     * `device.command_result`), buffering in bounded memory (64 frames, 5-min TTL) if the WebSocket
     * is temporarily reconnecting across Wi-Fi/5G handoff or airplane-mode baseband recovery.
     */
    fun sendReliableControlEnvelope(type: String, block: Envelope.Builder.() -> Unit): Boolean {
        val env = buildOutboundEnvelope(type, block)
        val ws = activeWebSocket
        if (ws != null && connected.get() && ws.send(env.toByteArray().toByteString())) {
            return true
        }
        controlReplayBuffer.enqueue(env)
        ensureConnectedOrProbe()
        return false
    }

    private fun buildOutboundEnvelope(type: String, block: Envelope.Builder.() -> Unit): Envelope {
        return Envelope.newBuilder()
            .setSeq(seqGen.incrementAndGet())
            .setAck(lastReceivedServerSeq.get())
            .setMsgId(UUID.randomUUID().toString())
            .setType(type)
            .setTimestampMs(System.currentTimeMillis())
            .setSenderRole(DeviceRole.DEVICE_ROLE_ANDROID)
            .setDeviceId(resolveLocalDeviceId(config.serverWsUrl))
            .apply(block)
            .build()
    }

    private data class EndpointProbeWinner(
        val wsUrl: String,
        val rttMs: Long,
        val nodeLabel: String
    )

    private fun raceFastestEndpoint(endpoints: List<String>): EndpointProbeWinner? {
        if (endpoints.isEmpty()) return null
        val ecs = ExecutorCompletionService<EndpointProbeWinner?>(raceExecutor)
        val inFlightCalls = ConcurrentHashMap.newKeySet<okhttp3.Call>()

        for (ep in endpoints) {
            ecs.submit(Callable {
                val baseUrl = GatewayConfig.normalizeEnrollServerBaseUrl(ep)
                if (baseUrl.isEmpty()) return@Callable null
                val isTls = baseUrl.startsWith("https://", ignoreCase = true)
                val probeClient = getOrCreateOkHttpClient(isTls).newBuilder()
                    .connectTimeout(3200, TimeUnit.MILLISECONDS)
                    .readTimeout(2500, TimeUnit.MILLISECONDS)
                    .callTimeout(3800, TimeUnit.MILLISECONDS)
                    .build()
                val req = Request.Builder().url("$baseUrl/healthz").get().build()
                val warmCall = probeClient.newCall(req)
                inFlightCalls.add(warmCall)
                try {
                    val tCold = System.currentTimeMillis()
                    var body = ""
                    val warmOk = warmCall.execute().use { resp ->
                        body = resp.body?.string().orEmpty()
                        resp.isSuccessful
                    }
                    inFlightCalls.remove(warmCall)
                    if (!warmOk) return@Callable null
                    val coldMs = (System.currentTimeMillis() - tCold).coerceAtLeast(1L)

                    // Measure pure 1-RTT wire latency on the warm TLS 1.3 connection pool
                    val rttCall = probeClient.newCall(req)
                    inFlightCalls.add(rttCall)
                    val t0 = System.currentTimeMillis()
                    val pureRtt = runCatching {
                        rttCall.execute().use { resp2 ->
                            if (resp2.isSuccessful) {
                                body = resp2.body?.string().orEmpty()
                                (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                            } else {
                                coldMs
                            }
                        }
                    }.getOrDefault(coldMs)
                    inFlightCalls.remove(rttCall)

                    val label = RelayNodeDisplay(ep, body).summary(pureRtt)
                    EndpointProbeWinner(ep, pureRtt, label)
                } catch (_: Throwable) {
                    null
                } finally {
                    inFlightCalls.remove(warmCall)
                }
            })
        }

        val collected = mutableListOf<EndpointProbeWinner>()
        var remaining = endpoints.size
        val first = runCatching { ecs.poll(3900L, TimeUnit.MILLISECONDS)?.get() }.getOrNull()
        remaining--
        if (first != null) {
            collected.add(first)
            // Short 650ms grace window so sibling regional node with slower cold DNS but far lower pure RTT wins cleanly
            val deadline = System.currentTimeMillis() + 650L
            while (remaining > 0) {
                val waitMs = (deadline - System.currentTimeMillis()).coerceAtLeast(1L)
                val pollRes = ecs.poll(waitMs, TimeUnit.MILLISECONDS) ?: break
                remaining--
                runCatching { pollRes.get() }.getOrNull()?.let { collected.add(it) }
            }
        } else {
            while (remaining > 0) {
                val pollRes = ecs.poll(2000L, TimeUnit.MILLISECONDS) ?: break
                remaining--
                val candidate = runCatching { pollRes.get() }.getOrNull()
                if (candidate != null) {
                    collected.add(candidate)
                    break
                }
            }
        }
        for (c in inFlightCalls) {
            runCatching { c.cancel() }
        }
        return collected.minByOrNull { it.rttMs }
    }

    private fun reevaluateFasterRegionalNodeOnRouteChange() {
        if (isCallActive()) return
        val endpoints = config.configuredWsEndpoints()
        if (endpoints.size < 2) return
        scope.launch {
            val winner = raceFastestEndpoint(endpoints) ?: return@launch
            if (isCallActive()) return@launch
            val curBase = GatewayConfig.normalizeEnrollServerBaseUrl(activeEndpointUrl)
            val winBase = GatewayConfig.normalizeEnrollServerBaseUrl(winner.wsUrl)
            val curRtt = lastRttMs.get()
            if (winBase.isNotEmpty() && !winBase.equals(curBase, ignoreCase = true) &&
                (curRtt < 0L || winner.rttMs + 25L < curRtt)
            ) {
                Log.i(TAG, "Switching to faster regional node after route change: ${winner.nodeLabel}")
                openWebSocketToUrl(winner.wsUrl, winner.nodeLabel)
            }
        }
    }

    private fun connectNow() {
        if (!started.get()) return
        val endpoints = config.configuredWsEndpoints()
        if (endpoints.isEmpty()) return

        // The current relay owns the PeerConnection and the ICE credentials.
        if (isCallActive() && retryAttempt <= 1 && activeEndpointUrl.isNotBlank()) {
            openWebSocketToUrl(activeEndpointUrl, activeNodeSummary)
            return
        }
        if (endpoints.size == 1) {
            openWebSocketToUrl(endpoints[0], RelayNodeDisplay(endpoints[0]).summary())
            return
        }

        val winner = raceFastestEndpoint(endpoints)
        if (winner != null) {
            openWebSocketToUrl(winner.wsUrl, winner.nodeLabel)
        } else {
            // If probes time out, alternate direct WebSocket attempts across nodes.
            val pickIdx = (rrFallbackIndex.getAndIncrement() % endpoints.size.toLong()).toInt()
            val fallbackEp = endpoints[pickIdx]
            openWebSocketToUrl(fallbackEp, RelayNodeDisplay(fallbackEp).summary())
        }
    }

    @Synchronized
    private fun openWebSocketToUrl(rawUrl: String, nodeSummary: String) {
        if (!started.get() || rawUrl.isBlank()) return
        val devId = resolveLocalDeviceId(rawUrl)
        val url = rewriteGenericDeviceIdInUrl(rawUrl, devId)
        activeEndpointUrl = url
        activeNodeSummary = nodeSummary

        val isTls = url.startsWith("wss://", ignoreCase = true)
        val client = getOrCreateOkHttpClient(isTls)
        val reqBuilder = Request.Builder().url(url)
        val token = config.bearerToken
        if (token.isNotBlank()) {
            reqBuilder.header("Authorization", "Bearer $token")
        }

        val oldWs = activeWebSocket
        activeWebSocket = null
        oldWs?.cancel()

        val newWs = client.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (webSocket !== activeWebSocket) return
                retryAttempt = 0
                lastServerMessageMs.set(System.currentTimeMillis())
                updateConnected(true)
                startHeartbeatLoop(webSocket)
                replayPendingControlEnvelopes(webSocket)
                replayUnackedSms()
                Log.i(TAG, "Connected to CellBridge Server [$nodeSummary] ($url)")
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                if (webSocket !== activeWebSocket) return
                lastServerMessageMs.set(System.currentTimeMillis())
                runCatching {
                    val env = Envelope.parseFrom(bytes.toByteArray())
                    if (env.seq > 0) {
                        lastReceivedServerSeq.set(env.seq)
                    }
                    if (env.hasSmsAck() && env.type == "sms.ack" &&
                        env.senderRole == DeviceRole.DEVICE_ROLE_SERVER) {
                        markInboundSmsAcked(env.smsAck.msgId)
                    }
                    if (env.type == "pong" && env.hasHeartbeat() && env.heartbeat.clientTimeMs > 0L) {
                        val rtt = (System.currentTimeMillis() - env.heartbeat.clientTimeMs).coerceAtLeast(0L)
                        lastRttMs.set(rtt)
                    }
                    inboundDispatchExecutor.execute {
                        runCatching { onEnvelopeReceived(env) }
                            .onFailure { err -> Log.e(TAG, "Envelope handler error (${env.type}): ${err.message}", err) }
                    }
                }.onFailure { err ->
                    Log.w(TAG, "Failed parsing server Protobuf envelope: ${err.message}")
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(code, reason)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (webSocket !== activeWebSocket) return
                handleDisconnect("closed($code: $reason)")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (webSocket !== activeWebSocket) return
                handleDisconnect("failure(${t.message})")
            }
        })
        activeWebSocket = newWs
    }

    private fun handleDisconnect(reason: String) {
        heartbeatJob?.cancel()
        updateConnected(false)
        if (!started.get()) return

        val baseDelayMs = min(30_000L, 500L shl retryAttempt.coerceAtMost(6))
        val jitteredMs = Random.nextLong(baseDelayMs / 2, baseDelayMs + 1)
        retryAttempt++
        Log.w(TAG, "Signaling disconnected ($reason); reconnecting in ${jitteredMs}ms (attempt #$retryAttempt)")
        scheduleReconnect(jitteredMs)
    }

    private fun scheduleReconnect(delayMs: Long) {
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            if (delayMs > 0) delay(delayMs)
            if (isActive && started.get() && !connected.get()) {
                connectNow()
            }
        }
    }

    private fun startHeartbeatLoop(ws: WebSocket) {
        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            var lastReplay = android.os.SystemClock.elapsedRealtime()
            while (isActive && connected.get() && activeWebSocket === ws) {
                delay(20_000L)
                if (activeWebSocket !== ws) break
                val now = android.os.SystemClock.elapsedRealtime()
                if (now - lastReplay >= 60_000L) {
                    lastReplay = now
                    if (unackedInboundSms.isNotEmpty()) replayUnackedSms()
                }
                val silentMs = System.currentTimeMillis() - lastServerMessageMs.get()
                if (silentMs > READ_LIVENESS_TIMEOUT_MS) {
                    Log.w(TAG, "No server frames/pongs received for ${silentMs}ms; resetting half-open WebSocket")
                    if (activeWebSocket === ws) {
                        activeWebSocket = null
                        ws.cancel()
                        handleDisconnect("liveness-timeout-${silentMs}ms")
                    }
                    break
                }
                val sent = sendEnvelope("ping") {
                    setHeartbeat(
                        Heartbeat.newBuilder()
                            .setClientTimeMs(System.currentTimeMillis())
                            .build()
                    )
                }
                if (!sent && activeWebSocket === ws) {
                    activeWebSocket = null
                    ws.cancel()
                    handleDisconnect("ping-write-failed")
                    break
                }
            }
        }
    }

    private fun replayPendingControlEnvelopes(ws: WebSocket) {
        val queued = controlReplayBuffer.drainFresh()
        for (idx in queued.indices) {
            val env = queued[idx]
            if (!ws.send(env.toByteArray().toByteString())) {
                for (rem in idx until queued.size) {
                    controlReplayBuffer.enqueue(queued[rem])
                }
                break
            }
        }
    }

    private fun replayUnackedSms() {
        val sorted = unackedInboundSms.values.sortedBy { it.timestampMs }
        for (sms in sorted) {
            sendEnvelope("sms.inbound") {
                setSmsInbound(sms)
            }
        }
    }

    private fun loadDurableUnackedSms() {
        runCatching {
            val cutoffMs = System.currentTimeMillis() - MAX_DURABLE_SMS_AGE_MS
            var prunedStale = 0
            val editor = durableQueuePrefs.edit()
            for ((msgId, encoded) in durableQueuePrefs.all) {
                val b64 = encoded as? String ?: continue
                val raw = Base64.decode(b64, Base64.NO_WRAP)
                val parsed = SmsInbound.parseFrom(raw)
                if (parsed.timestampMs in 1 until cutoffMs) {
                    editor.remove(msgId).remove("arrival:$msgId")
                    prunedStale++
                } else {
                    unackedInboundSms[msgId] = parsed
                }
            }
            if (prunedStale > 0) {
                editor.apply()
            }
            if (unackedInboundSms.isNotEmpty()) {
                Log.i(TAG, "Restored ${unackedInboundSms.size} un-acked inbound SMS (pruned $prunedStale stale >7d)")
            }
        }.onFailure { err ->
            Log.w(TAG, "loadDurableUnackedSms warning: ${err.message}")
        }
    }

    private fun persistUnackedSms(sms: SmsInbound, localArrival: Long) {
        runCatching {
            val editor = durableQueuePrefs.edit()
            if (unackedInboundSms.size > 200) {
                val oldest = unackedInboundSms.values.minByOrNull { it.timestampMs }
                if (oldest != null && oldest.msgId != sms.msgId) {
                    unackedInboundSms.remove(oldest.msgId)
                    editor.remove(oldest.msgId).remove("arrival:${oldest.msgId}")
                }
            }
            val b64 = Base64.encodeToString(sms.toByteArray(), Base64.NO_WRAP)
            if (localArrival > 0L) editor.putLong("arrival:${sms.msgId}", localArrival)
            editor.putString(sms.msgId, b64).apply()
        }
    }

    private fun removePersistedUnackedSms(msgId: String) {
        runCatching {
            durableQueuePrefs.edit().remove(msgId).remove("arrival:$msgId").apply()
        }
    }

    private fun updateConnected(isOnline: Boolean) {
        if (!isOnline) {
            lastRttMs.set(-1L)
        }
        val prev = connected.getAndSet(isOnline)
        if (prev != isOnline) {
            onConnectionChanged(isOnline)
        }
    }

    @Synchronized
    private fun getOrCreateOkHttpClient(isTls: Boolean): OkHttpClient {
        val sig = "$isTls|${config.caCertPem.hashCode()}|${config.clientCertPem.hashCode()}|${config.clientKeyPem.hashCode()}"
        val existing = sharedHttpClient
        if (existing != null && sharedClientSignature == sig) {
            return existing
        }
        shutdownClient(existing)
        val fresh = buildOkHttpClient(isTls)
        sharedHttpClient = fresh
        sharedClientSignature = sig
        return fresh
    }

    private fun shutdownClient(client: OkHttpClient?) {
        if (client == null) return
        runCatching {
            client.dispatcher.executorService.shutdown()
            client.connectionPool.evictAll()
        }
    }

    private fun buildOkHttpClient(isTls: Boolean): OkHttpClient {
        val builder = OkHttpClient.Builder()
            .pingInterval(20, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS)

        if (!isTls) {
            return builder.build()
        }

        val tlsSpec = ConnectionSpec.Builder(ConnectionSpec.MODERN_TLS)
            .tlsVersions(TlsVersion.TLS_1_3, TlsVersion.TLS_1_2)
            .build()
        builder.connectionSpecs(listOf(tlsSpec))

        runCatching {
            val caPem = config.caCertPem
            val clientCertPem = config.clientCertPem
            val clientKeyPem = config.clientKeyPem

            if (caPem.isNotBlank() || (clientCertPem.isNotBlank() && clientKeyPem.isNotBlank())) {
                val cf = CertificateFactory.getInstance("X.509")

                val systemTm = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply {
                    init(null as KeyStore?)
                }.trustManagers.filterIsInstance<X509TrustManager>().first()

                val trustManager: X509TrustManager = if (caPem.isNotBlank()) {
                    val caCert = cf.generateCertificate(
                        ByteArrayInputStream(caPem.toByteArray(Charsets.UTF_8))
                    ) as X509Certificate
                    val trustStore = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
                        load(null, null)
                        setCertificateEntry("ca", caCert)
                    }
                    val pinnedTm = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply {
                        init(trustStore)
                    }.trustManagers.filterIsInstance<X509TrustManager>().first()
                    // Trust both the pinned CellBridge Root CA and public system CAs (e.g. Let's Encrypt ISRG Root X1).
                    object : X509TrustManager {
                        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                            pinnedTm.checkClientTrusted(chain, authType)
                        }
                        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                            try {
                                pinnedTm.checkServerTrusted(chain, authType)
                            } catch (_: Exception) {
                                systemTm.checkServerTrusted(chain, authType)
                            }
                        }
                        override fun getAcceptedIssuers(): Array<X509Certificate> =
                            pinnedTm.acceptedIssuers + systemTm.acceptedIssuers
                    }
                } else {
                    systemTm
                }

                var keyManagers: Array<KeyManager>? = null
                if (clientCertPem.isNotBlank() && clientKeyPem.isNotBlank()) {
                    val clientCert = cf.generateCertificate(
                        ByteArrayInputStream(clientCertPem.toByteArray(Charsets.UTF_8))
                    ) as X509Certificate
                    val privKey = parsePkcs8PrivateKey(clientKeyPem)
                    // Direct X509ExtendedKeyManager bypasses Android PKCS12 KeyStore algorithm restrictions
                    keyManagers = arrayOf(DirectClientKeyManager(privKey, arrayOf(clientCert)))
                }

                val sslContext = SSLContext.getInstance("TLS").apply {
                    init(keyManagers, arrayOf(trustManager), SecureRandom())
                }
                builder.sslSocketFactory(sslContext.socketFactory, trustManager)
                // When pinned strictly to the user's private CellBridge Root CA (single-entry trustStore),
                // allow DDNS / Docker NAT / Tailscale IPs whose SANs changed after initial bootstrap.
                if (caPem.isNotBlank()) {
                    builder.hostnameVerifier { _, session -> session.peerCertificates.isNotEmpty() }
                }
            }
        }.onFailure { err ->
            Log.e(TAG, "Custom mTLS SSLContext setup error: ${err.message}", err)
        }

        return builder.build()
    }

    private class DirectClientKeyManager(
        private val privateKey: PrivateKey,
        private val chain: Array<X509Certificate>
    ) : X509ExtendedKeyManager() {
        override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?): Array<String> = arrayOf(ALIAS)
        override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?): String = ALIAS
        override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?): String = ALIAS
        override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
        override fun getCertificateChain(alias: String?): Array<X509Certificate>? = if (alias == ALIAS) chain else null
        override fun getPrivateKey(alias: String?): PrivateKey? = if (alias == ALIAS) privateKey else null

        companion object {
            private const val ALIAS = "android-phb110-mtls"
        }
    }

    private fun parsePkcs8PrivateKey(pem: String): PrivateKey {
        val stripped = pem
            .replace("-----BEGIN PRIVATE KEY-----", "")
            .replace("-----END PRIVATE KEY-----", "")
            .replace("-----BEGIN EC PRIVATE KEY-----", "")
            .replace("-----END EC PRIVATE KEY-----", "")
            .replace("\\s".toRegex(), "")
        val der = Base64.decode(stripped, Base64.DEFAULT)
        val spec = PKCS8EncodedKeySpec(der)
        for (alg in listOf("EC", "Ed25519", "RSA")) {
            val key = runCatching { KeyFactory.getInstance(alg).generatePrivate(spec) }.getOrNull()
            if (key != null) return key
        }
        error("Unsupported PKCS#8 private key algorithm")
    }

    private fun resolveLocalDeviceId(wsUrl: String): String {
        return resolveDeviceIdFromUrl(wsUrl, DeviceProfile.defaultDeviceId())
    }

    companion object {
        private const val TAG = "SignalingClient"
        private const val DURABLE_SMS_PREFS = "cellbridge_unacked_inbound_sms"
        private const val READ_LIVENESS_TIMEOUT_MS = 55_000L
        private const val MAX_DURABLE_SMS_AGE_MS = 7L * 24L * 3600L * 1000L

        internal fun resolveDeviceIdFromUrl(wsUrl: String, hardwareDefaultId: String): String {
            val qIndex = wsUrl.indexOf('?')
            if (qIndex >= 0 && qIndex + 1 < wsUrl.length) {
                val query = wsUrl.substring(qIndex + 1).substringBefore('#')
                for (pair in query.split('&')) {
                    val kv = pair.split('=', limit = 2)
                    if (kv.size == 2 && kv[0].equals("device_id", ignoreCase = true)) {
                        val candidate = kv[1].trim()
                        if (candidate.isNotEmpty() && !candidate.equals("android-gateway", ignoreCase = true)) {
                            return candidate
                        }
                    }
                }
            }
            return hardwareDefaultId.ifBlank { "android-gateway" }
        }

        internal fun rewriteGenericDeviceIdInUrl(wsUrl: String, resolvedDeviceId: String): String {
            return wsUrl.replace("device_id=android-gateway", "device_id=$resolvedDeviceId")
        }
    }
}

/**
 * Bounded, TTL-pruned FIFO buffer for critical Android control frames (`call.hangup`,
 * `call.state_changed`, `sms.send_result`, `device.command_result`) emitted during transient
 * network handoffs or airplane-mode baseband self-healing cycles.
 */
internal class ControlFrameReplayBuffer(
    private val maxFrames: Int = 64,
    private val ttlMs: Long = 5L * 60L * 1000L
) {
    private val lock = Any()
    private val queue = java.util.ArrayDeque<Envelope>()

    fun enqueue(env: Envelope, nowMs: Long = System.currentTimeMillis()) {
        synchronized(lock) {
            pruneExpiredLocked(nowMs)
            while (queue.size >= maxFrames) {
                queue.removeFirst()
            }
            queue.addLast(env)
        }
    }

    fun drainFresh(nowMs: Long = System.currentTimeMillis()): List<Envelope> {
        synchronized(lock) {
            pruneExpiredLocked(nowMs)
            val drained = queue.toList()
            queue.clear()
            return drained
        }
    }

    private fun pruneExpiredLocked(nowMs: Long) {
        val cutoff = nowMs - ttlMs
        val iter = queue.iterator()
        while (iter.hasNext()) {
            val item = iter.next()
            if (item.timestampMs in 1 until cutoff) {
                iter.remove()
            }
        }
    }
}
