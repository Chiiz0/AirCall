package com.cellbridge.agent.signaling

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.util.Base64
import android.util.Log
import com.cellbridge.agent.config.GatewayConfig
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
import java.security.KeyFactory
import java.security.KeyStore
import java.security.SecureRandom
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.KeyManager
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager
import kotlin.math.min
import kotlin.random.Random

/**
 * Resilient TLS 1.3 + mTLS Protobuf WebSocket client with exponential backoff,
 * instant network-callback wakeup, and un-acked inbound SMS replay buffer.
 */
class SignalingClient(
    private val context: Context,
    private val onEnvelopeReceived: (Envelope) -> Unit,
    private val onConnectionChanged: (Boolean) -> Unit
) {

    private val config = GatewayConfig(context)
    private val connectivityManager = context.getSystemService(ConnectivityManager::class.java)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val seqGen = AtomicLong(0L)
    private val lastReceivedServerSeq = AtomicLong(0L)
    private val started = AtomicBoolean(false)
    private val connected = AtomicBoolean(false)

    private val unackedInboundSms = ConcurrentHashMap<String, SmsInbound>()

    @Volatile
    private var activeWebSocket: WebSocket? = null
    private var reconnectJob: Job? = null
    private var heartbeatJob: Job? = null
    private var retryAttempt = 0

    val isConnected: Boolean
        get() = connected.get()

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (started.get() && !connected.get()) {
                Log.i(TAG, "Network available; scheduling immediate WebSocket reconnect")
                retryAttempt = 0
                scheduleReconnect(0L)
            }
        }
    }

    fun start() {
        if (started.getAndSet(true)) return
        runCatching {
            val req = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            connectivityManager?.registerNetworkCallback(req, networkCallback)
        }
        connectNow()
    }

    fun stop() {
        started.set(false)
        runCatching { connectivityManager?.unregisterNetworkCallback(networkCallback) }
        reconnectJob?.cancel()
        heartbeatJob?.cancel()
        activeWebSocket?.close(1000, "Service stopping")
        activeWebSocket = null
        updateConnected(false)
    }

    fun reconnectWithLatestConfig() {
        retryAttempt = 0
        activeWebSocket?.close(1000, "Config updated")
        activeWebSocket = null
        scheduleReconnect(100L)
    }

    fun sendReliableInboundSms(sms: SmsInbound) {
        unackedInboundSms[sms.msgId] = sms
        sendEnvelope("sms.inbound") {
            setSmsInbound(sms)
        }
    }

    fun markInboundSmsAcked(msgId: String) {
        unackedInboundSms.remove(msgId)
    }

    fun sendEnvelope(type: String, block: Envelope.Builder.() -> Unit): Boolean {
        val env = Envelope.newBuilder()
            .setSeq(seqGen.incrementAndGet())
            .setAck(lastReceivedServerSeq.get())
            .setMsgId(UUID.randomUUID().toString())
            .setType(type)
            .setTimestampMs(System.currentTimeMillis())
            .setSenderRole(DeviceRole.DEVICE_ROLE_ANDROID)
            .setDeviceId("phb110")
            .apply(block)
            .build()

        val ws = activeWebSocket ?: return false
        if (!connected.get()) return false
        return ws.send(env.toByteArray().toByteString())
    }

    private fun connectNow() {
        if (!started.get()) return
        val url = config.serverWsUrl
        if (url.isBlank()) return

        val client = buildOkHttpClient(url.startsWith("wss://", ignoreCase = true))
        val reqBuilder = Request.Builder().url(url)
        val token = config.bearerToken
        if (token.isNotBlank()) {
            reqBuilder.header("Authorization", "Bearer $token")
        }

        activeWebSocket = client.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                retryAttempt = 0
                updateConnected(true)
                startHeartbeatLoop()
                replayUnackedSms()
                Log.i(TAG, "Connected to CellBridge Server ($url)")
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                runCatching {
                    val env = Envelope.parseFrom(bytes.toByteArray())
                    if (env.seq > 0) {
                        lastReceivedServerSeq.set(env.seq)
                    }
                    if (env.hasSmsAck()) {
                        markInboundSmsAcked(env.smsAck.msgId)
                    }
                    onEnvelopeReceived(env)
                }.onFailure { err ->
                    Log.w(TAG, "Failed parsing server Protobuf envelope: ${err.message}")
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(code, reason)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                handleDisconnect("closed($code: $reason)")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                handleDisconnect("failure(${t.message})")
            }
        })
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

    private fun startHeartbeatLoop() {
        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            while (isActive && connected.get()) {
                delay(25_000L)
                sendEnvelope("ping") {
                    setHeartbeat(
                        Heartbeat.newBuilder()
                            .setClientTimeMs(System.currentTimeMillis())
                            .build()
                    )
                }
            }
        }
    }

    private fun replayUnackedSms() {
        for (sms in unackedInboundSms.values) {
            sendEnvelope("sms.inbound") {
                setSmsInbound(sms)
            }
        }
    }

    private fun updateConnected(isOnline: Boolean) {
        val prev = connected.getAndSet(isOnline)
        if (prev != isOnline) {
            onConnectionChanged(isOnline)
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

                val trustManager: X509TrustManager = if (caPem.isNotBlank()) {
                    val caCert = cf.generateCertificate(
                        ByteArrayInputStream(caPem.toByteArray(Charsets.UTF_8))
                    ) as X509Certificate
                    val trustStore = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
                        load(null, null)
                        setCertificateEntry("ca", caCert)
                    }
                    val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply {
                        init(trustStore)
                    }
                    tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
                } else {
                    val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply {
                        init(null as KeyStore?)
                    }
                    tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
                }

                var keyManagers: Array<KeyManager>? = null
                if (clientCertPem.isNotBlank() && clientKeyPem.isNotBlank()) {
                    val clientCert = cf.generateCertificate(
                        ByteArrayInputStream(clientCertPem.toByteArray(Charsets.UTF_8))
                    ) as X509Certificate
                    val privKey = parsePkcs8PrivateKey(clientKeyPem)
                    val ksPass = "cellbridge".toCharArray()
                    val keyStore = KeyStore.getInstance("PKCS12").apply {
                        load(null, null)
                        setKeyEntry("android-mtls", privKey, ksPass, arrayOf(clientCert))
                    }
                    val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply {
                        init(keyStore, ksPass)
                    }
                    keyManagers = kmf.keyManagers
                }

                val sslContext = SSLContext.getInstance("TLS").apply {
                    init(keyManagers, arrayOf(trustManager), SecureRandom())
                }
                builder.sslSocketFactory(sslContext.socketFactory, trustManager)
            }
        }.onFailure { err ->
            Log.e(TAG, "Custom mTLS SSLContext setup warning: ${err.message}", err)
        }

        return builder.build()
    }

    private fun parsePkcs8PrivateKey(pem: String) = run {
        val stripped = pem
            .replace("-----BEGIN PRIVATE KEY-----", "")
            .replace("-----END PRIVATE KEY-----", "")
            .replace("\\s".toRegex(), "")
        val der = Base64.decode(stripped, Base64.DEFAULT)
        val spec = PKCS8EncodedKeySpec(der)
        for (alg in listOf("Ed25519", "EC", "RSA")) {
            val key = runCatching { KeyFactory.getInstance(alg).generatePrivate(spec) }.getOrNull()
            if (key != null) return@run key
        }
        error("Unsupported PKCS#8 private key algorithm")
    }

    companion object {
        private const val TAG = "SignalingClient"
    }
}
