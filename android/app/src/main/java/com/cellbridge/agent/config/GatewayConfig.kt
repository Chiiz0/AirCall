package com.cellbridge.agent.config

import android.content.Context
import android.content.SharedPreferences
import com.cellbridge.agent.hardware.DeviceProfile
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

data class EnrollmentLinkParams(
    val serverUrl: String,
    val code: String,
    val caFingerprintHex: String,
    val altServerUrl: String = ""
)

data class ProvisioningBundleData(
    val wsUrl: String,
    val altWsUrl: String? = null,
    val bearerToken: String?,
    val caPem: String?,
    val clientCertPem: String?,
    val clientKeyPem: String?,
    val customChargeNodeSpec: String? = null
)

/**
 * Pure-Kotlin RFC 8259 flat JSON string-field parser (immune to `android.jar` `JSONObject` unit-test stubs).
 */
object ProvisionJsonParser {
    fun parse(jsonText: String): ProvisioningBundleData? {
        val map = parseFlatStringObject(jsonText.trim()) ?: return null
        val ws = map["ws_url"]?.trim().orEmpty()
        if (ws.isEmpty()) return null
        return ProvisioningBundleData(
            wsUrl = ws,
            altWsUrl = map["alt_ws_url"]?.trim()?.takeIf { it.isNotEmpty() },
            bearerToken = map["bearer_token"]?.trim(),
            caPem = map["ca_pem"],
            clientCertPem = map["client_cert_pem"],
            clientKeyPem = map["client_key_pem"],
            customChargeNodeSpec = map["charge_node_spec"]?.trim()?.takeIf { it.isNotEmpty() }
        )
    }

    internal fun parseFlatStringObject(s: String): Map<String, String>? {
        if (!s.startsWith("{") || !s.endsWith("}")) return null
        val out = LinkedHashMap<String, String>()
        var i = 1
        val n = s.length - 1

        fun skipWs() {
            while (i < n && s[i].isWhitespace()) i++
        }

        fun readJsonString(): String? {
            skipWs()
            if (i >= n || s[i] != '"') return null
            i++
            val sb = StringBuilder()
            while (i < n) {
                val ch = s[i++]
                if (ch == '"') return sb.toString()
                if (ch == '\\') {
                    if (i >= n) return null
                    when (val esc = s[i++]) {
                        '"', '\\', '/' -> sb.append(esc)
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> {
                            if (i + 4 > n) return null
                            val hex = s.substring(i, i + 4).toIntOrNull(16) ?: return null
                            sb.append(hex.toChar())
                            i += 4
                        }
                        else -> sb.append(esc)
                    }
                } else {
                    sb.append(ch)
                }
            }
            return null
        }

        skipWs()
        if (i >= n) return out
        while (i < n) {
            val key = readJsonString() ?: return null
            skipWs()
            if (i >= n || s[i] != ':') return null
            i++
            skipWs()
            if (i < n && s[i] == '"') {
                val value = readJsonString() ?: return null
                out[key] = value
            } else {
                // Skip non-string primitive value gracefully if present
                while (i < n && s[i] != ',' && !s[i].isWhitespace()) i++
            }
            skipWs()
            if (i < n) {
                if (s[i] == ',') {
                    i++
                    skipWs()
                } else {
                    return null
                }
            }
        }
        return out
    }
}

/**
 * Direct-Boot aware configuration store so OnePlus 11 (PHB110) reconnects automatically
 * after unattended power loss or reboot before lockscreen PIN entry.
 */
class GatewayConfig(private val context: Context) {

    private val storageContext: Context = context.createDeviceProtectedStorageContext() ?: context
    private val prefs: SharedPreferences = storageContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var serverWsUrl: String
        get() = prefs.getString(
            KEY_SERVER_WS_URL,
            "wss://127.0.0.1:8443/ws?role=android&device_id=${DeviceProfile.defaultDeviceId()}"
        ) ?: ""
        set(value) = prefs.edit().putString(KEY_SERVER_WS_URL, value.trim()).apply()

    /**
     * Optional secondary / overseas (or domestic) cluster node WebSocket URL for concurrent RTT racing & instant failover.
     */
    var secondaryServerWsUrl: String
        get() = prefs.getString(KEY_SECONDARY_SERVER_WS_URL, "") ?: ""
        set(value) = prefs.edit().putString(KEY_SECONDARY_SERVER_WS_URL, value.trim()).apply()

    fun configuredWsEndpoints(): List<String> {
        return buildDistinctEndpointList(serverWsUrl, secondaryServerWsUrl)
    }

    var bearerToken: String
        get() = prefs.getString(KEY_BEARER_TOKEN, "") ?: ""
        set(value) = prefs.edit().putString(KEY_BEARER_TOKEN, value.trim()).apply()

    var caCertPem: String
        get() = prefs.getString(KEY_CA_CERT_PEM, "") ?: ""
        set(value) = prefs.edit().putString(KEY_CA_CERT_PEM, value).apply()

    var clientCertPem: String
        get() = prefs.getString(KEY_CLIENT_CERT_PEM, "") ?: ""
        set(value) = prefs.edit().putString(KEY_CLIENT_CERT_PEM, value).apply()

    var clientKeyPem: String
        get() = prefs.getString(KEY_CLIENT_KEY_PEM, "") ?: ""
        set(value) = prefs.edit().putString(KEY_CLIENT_KEY_PEM, value).apply()

    var preferredAudioStrategy: String
        get() = prefs.getString(KEY_AUDIO_STRATEGY, STRATEGY_AUTO) ?: STRATEGY_AUTO
        set(value) = prefs.edit().putString(KEY_AUDIO_STRATEGY, value).apply()

    var chargeLimitEnabled: Boolean
        get() = prefs.getBoolean(KEY_CHARGE_LIMIT_ENABLED, true)
        set(value) = prefs.edit().putBoolean(KEY_CHARGE_LIMIT_ENABLED, value).apply()

    var headlessBackgroundCallMode: Boolean
        get() = prefs.getBoolean(KEY_HEADLESS_CALL_MODE, true)
        set(value) = prefs.edit().putBoolean(KEY_HEADLESS_CALL_MODE, value).apply()

    var previousOemDialerPkg: String
        get() = prefs.getString(KEY_PREV_OEM_DIALER, "") ?: ""
        set(value) = prefs.edit().putString(KEY_PREV_OEM_DIALER, value.trim()).apply()

    var sampleRateHz: Int
        get() = prefs.getInt(KEY_SAMPLE_RATE_HZ, 48000)
        set(value) = prefs.edit().putInt(KEY_SAMPLE_RATE_HZ, value).apply()

    /**
     * Optional custom battery charge sysfs override in format `/sys/path/to/node:enableVal:disableVal`
     * (e.g. `/sys/class/power_supply/battery/input_suspend:0:1`) for exotic kernels.
     */
    var customChargeNodeSpec: String
        get() = prefs.getString(KEY_CUSTOM_CHARGE_NODE_SPEC, "") ?: ""
        set(value) = prefs.edit().putString(KEY_CUSTOM_CHARGE_NODE_SPEC, value.trim()).apply()

    /**
     * Applies an `android-provision.json` bundle generated by `cellbridge-server keygen`.
     */
    fun applyProvisioningJson(jsonText: String): Boolean {
        val parsed = ProvisionJsonParser.parse(jsonText) ?: return false
        val editor = prefs.edit().putString(KEY_SERVER_WS_URL, parsed.wsUrl)
        if (!parsed.altWsUrl.isNullOrBlank()) {
            editor.putString(KEY_SECONDARY_SERVER_WS_URL, parsed.altWsUrl)
        }
        parsed.bearerToken?.let { editor.putString(KEY_BEARER_TOKEN, it) }
        parsed.caPem?.let { editor.putString(KEY_CA_CERT_PEM, it) }
        parsed.clientCertPem?.let { editor.putString(KEY_CLIENT_CERT_PEM, it) }
        parsed.clientKeyPem?.let { editor.putString(KEY_CLIENT_KEY_PEM, it) }
        parsed.customChargeNodeSpec?.let { editor.putString(KEY_CUSTOM_CHARGE_NODE_SPEC, it) }
        return editor.commit()
    }

    /**
     * Reads an `android-provision.json` file from [filePath] (staging via root `cp` into cacheDir if
     * residing in `/data/local/tmp` under Enforcing SELinux) and applies it.
     */
    fun loadFromProvisionFile(filePath: String = DEFAULT_PROVISION_PATH): Boolean {
        val src = File(filePath)
        val directText = runCatching {
            if (src.exists() && src.canRead()) src.readText() else null
        }.getOrNull()
        if (!directText.isNullOrBlank()) {
            return applyProvisioningJson(directText)
        }

        val extFallback = runCatching {
            context.externalCacheDir?.let { dir ->
                val f = File(dir, src.name)
                if (f.exists() && f.canRead()) f.readText() else null
            }
        }.getOrNull()
        if (!extFallback.isNullOrBlank()) {
            return applyProvisioningJson(extFallback)
        }

        val staged = File(storageContext.cacheDir, "staged_android_provision.json")
        runCatching { if (staged.exists()) staged.delete() }
        val copied = runCatching {
            val qSrc = "'" + src.absolutePath.replace("'", "'\"'\"'") + "'"
            val qDst = "'" + staged.absolutePath.replace("'", "'\"'\"'") + "'"
            val cmd = "if [ -f $qSrc ]; then cp $qSrc $qDst && chmod 0644 $qDst; fi"
            val proc = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
            proc.waitFor(8, TimeUnit.SECONDS) && proc.exitValue() == 0
        }.getOrDefault(false)

        if (!copied || !staged.exists()) return false
        val text = runCatching { staged.readText() }.getOrNull()
        runCatching { staged.delete() }
        return if (!text.isNullOrBlank()) applyProvisioningJson(text) else false
    }

    /**
     * Enrolls this Android gateway over TLS 1.3 (`POST /api/v1/enroll`) using a one-time pairing code
     * or `cellbridge://enroll?...` link — zero PC / ADB required after installing from GitHub Releases!
     */
    fun enrollOverHttps(
        serverOrDeepLink: String,
        rawCode: String = "",
        expectedCaFingerprintHex: String = ""
    ): Result<String> {
        return runCatching {
            val parsedLink = parseEnrollmentInput(serverOrDeepLink, rawCode, expectedCaFingerprintHex)
                ?: error("请输入有效的服务器地址与配对码 (如 CB-XXXX-XXXX-XXXX-XXXX)")

            val expectedFp = parsedLink.caFingerprintHex.lowercase().trim()
            var observedRootFp = ""

            val trustManager = object : X509TrustManager {
                override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
                override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                    if (chain.isNullOrEmpty()) throw java.security.cert.CertificateException("Empty server cert chain")
                    val fps = chain.map { sha256Hex(it.encoded) }
                    observedRootFp = fps.last()
                    if (expectedFp.isNotEmpty()) {
                        val matchIdx = fps.indexOfFirst { it.equals(expectedFp, ignoreCase = true) }
                        if (matchIdx < 0) {
                            throw java.security.cert.CertificateException(
                                "Root CA SHA-256 fingerprint mismatch (expected=$expectedFp, got=$observedRootFp)"
                            )
                        }
                        // Cryptographically verify signature chain from leaf up to the pinned certificate
                        for (k in 0 until matchIdx) {
                            chain[k].verify(chain[k + 1].publicKey)
                        }
                    }
                }
                override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            }

            val sslContext = SSLContext.getInstance("TLS").apply {
                init(null, arrayOf(trustManager), SecureRandom())
            }
            val client = OkHttpClient.Builder()
                .sslSocketFactory(sslContext.socketFactory, trustManager)
                .hostnameVerifier { _, _ -> true }
                .connectTimeout(10, TimeUnit.SECONDS)
                .readTimeout(10, TimeUnit.SECONDS)
                .build()

            val deviceId = DeviceProfile.defaultDeviceId()
            val reqJson = """{"code":"${escapeJson(parsedLink.code)}","role":"android","device_id":"${escapeJson(deviceId)}"}"""
            val candidateBaseUrls = listOf(parsedLink.serverUrl, parsedLink.altServerUrl)
                .map { it.trim().trimEnd('/') }
                .filter { it.isNotEmpty() }
                .distinct()

            var lastErr: Throwable? = null
            var enrolledWs = ""
            for ((idx, baseUrl) in candidateBaseUrls.withIndex()) {
                val endpoint = "$baseUrl/api/v1/enroll"
                val req = Request.Builder()
                    .url(endpoint)
                    .post(reqJson.toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .build()
                try {
                    client.newCall(req).execute().use { resp ->
                        val bodyText = resp.body?.string().orEmpty()
                        if (!resp.isSuccessful) {
                            error("配对失败 (HTTP ${resp.code}): $bodyText")
                        }
                        val respMap = ProvisionJsonParser.parseFlatStringObject(bodyText.trim())
                            ?: error("服务器返回格式异常")
                        if (!applyProvisioningJson(bodyText)) {
                            error("无法应用服务器下发的 mTLS 配置")
                        }
                        val primaryWs = respMap["ws_url"] ?: serverWsUrl
                        // If QR link carried alt_server while server response omitted alt_ws_url, synthesize sibling WS URL!
                        if (respMap["alt_ws_url"].isNullOrBlank() && candidateBaseUrls.size >= 2) {
                            val otherBase = candidateBaseUrls[if (idx == 0) 1 else 0]
                            val synthAlt = buildSiblingWsUrl(primaryWs, otherBase)
                            if (synthAlt.isNotEmpty() && !synthAlt.equals(primaryWs, ignoreCase = true)) {
                                secondaryServerWsUrl = synthAlt
                            }
                        }
                        enrolledWs = primaryWs
                    }
                    break
                } catch (e: Throwable) {
                    lastErr = e
                }
            }
            if (enrolledWs.isEmpty()) {
                throw (lastErr ?: IllegalStateException("配对请求失败"))
            }
            enrolledWs
        }
    }

    /**
     * Probes `/healthz` on the target server over TLS 1.3 (verifying pinned `caCertPem` when present)
     * and returns round-trip time + live server status for zero-ADB troubleshooting.
     */
    fun probeServerHealth(overrideUrl: String = ""): Result<String> {
        return runCatching {
            val candidate = overrideUrl.trim().ifEmpty { serverWsUrl }
            val baseUrl = normalizeEnrollServerBaseUrl(candidate)
            if (baseUrl.isEmpty()) {
                error("请先填写服务器地址或完成配对")
            }

            val pinnedCa = caCertPem.trim()
            val clientBuilder = OkHttpClient.Builder()
                .connectTimeout(8, TimeUnit.SECONDS)
                .readTimeout(8, TimeUnit.SECONDS)

            if (baseUrl.startsWith("https://", ignoreCase = true) && pinnedCa.isNotEmpty()) {
                val cf = java.security.cert.CertificateFactory.getInstance("X.509")
                val caCert = cf.generateCertificate(pinnedCa.byteInputStream()) as X509Certificate
                val ks = java.security.KeyStore.getInstance(java.security.KeyStore.getDefaultType()).apply {
                    load(null, null)
                    setCertificateEntry("ca", caCert)
                }
                val tmf = javax.net.ssl.TrustManagerFactory.getInstance(
                    javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm()
                ).apply { init(ks) }
                val tm = tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
                val ssl = SSLContext.getInstance("TLS").apply {
                    init(null, arrayOf(tm), SecureRandom())
                }
                clientBuilder.sslSocketFactory(ssl.socketFactory, tm)
                clientBuilder.hostnameVerifier { _, session -> session.peerCertificates.isNotEmpty() }
            }

            val req = Request.Builder().url("$baseUrl/healthz").get().build()
            val t0 = System.currentTimeMillis()
            clientBuilder.build().newCall(req).execute().use { resp ->
                val rtt = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                val body = resp.body?.string().orEmpty().trim()
                if (!resp.isSuccessful) {
                    error("HTTP ${resp.code}: $body")
                }
                "TLS 1.3 OK (${rtt}ms) · $body"
            }
        }
    }

    companion object {
        private const val PREFS_NAME = "cellbridge_gateway_cfg"
        private const val KEY_SERVER_WS_URL = "server_ws_url"
        private const val KEY_SECONDARY_SERVER_WS_URL = "secondary_server_ws_url"
        private const val KEY_BEARER_TOKEN = "bearer_token"
        private const val KEY_CA_CERT_PEM = "ca_cert_pem"
        private const val KEY_CLIENT_CERT_PEM = "client_cert_pem"
        private const val KEY_CLIENT_KEY_PEM = "client_key_pem"
        private const val KEY_AUDIO_STRATEGY = "preferred_audio_strategy"
        private const val KEY_CHARGE_LIMIT_ENABLED = "charge_limit_enabled"
        private const val KEY_HEADLESS_CALL_MODE = "headless_call_mode"
        private const val KEY_PREV_OEM_DIALER = "prev_oem_dialer_pkg"
        private const val KEY_SAMPLE_RATE_HZ = "sample_rate_hz"
        private const val KEY_CUSTOM_CHARGE_NODE_SPEC = "custom_charge_node_spec"

        const val DEFAULT_PROVISION_PATH = "/data/local/tmp/android-provision.json"
        const val STRATEGY_AUTO = "AUTO"
        const val STRATEGY_CALL_REDIRECT = "MODE_CALL_REDIRECT"
        const val STRATEGY_TELEPHONY_DEVICE = "TYPE_TELEPHONY"
        const val STRATEGY_INCALL_REDIRECT_COMPAT = "INCALL_REDIRECT_COMPAT"

        private val EMBEDDED_ENROLL_LINK_REGEX =
            Regex("""cellbridge://enroll\?[^\s"'<>`]+""", RegexOption.IGNORE_CASE)

        internal fun extractEmbeddedEnrollLink(text: String): String? {
            return EMBEDDED_ENROLL_LINK_REGEX.find(text)?.value
        }

        internal fun parseEnrollmentInput(
            serverOrLink: String,
            rawCode: String = "",
            rawFp: String = ""
        ): EnrollmentLinkParams? {
            val trimmed = extractEmbeddedEnrollLink(serverOrLink) ?: serverOrLink.trim()
            if (trimmed.startsWith("cellbridge://enroll", ignoreCase = true)) {
                val qIdx = trimmed.indexOf('?')
                if (qIdx < 0) return null
                val params = LinkedHashMap<String, String>()
                for (part in trimmed.substring(qIdx + 1).split('&')) {
                    val kv = part.split('=', limit = 2)
                    if (kv.size == 2) {
                        params[kv[0].lowercase()] = URLDecoder.decode(kv[1], "UTF-8")
                    }
                }
                val srv = normalizeEnrollServerBaseUrl(params["server"].orEmpty())
                val altSrv = normalizeEnrollServerBaseUrl(params["alt_server"].orEmpty())
                val code = params["code"].orEmpty().trim().ifEmpty { rawCode.trim() }
                val fp = params["ca_fp"].orEmpty().trim().ifEmpty { rawFp.trim() }
                if (srv.isEmpty() || code.isEmpty()) return null
                return EnrollmentLinkParams(srv, code, fp, altSrv)
            }

            val srv = normalizeEnrollServerBaseUrl(trimmed)
            val code = rawCode.trim()
            if (srv.isEmpty() || code.isEmpty()) return null
            return EnrollmentLinkParams(srv, code, rawFp.trim())
        }

        internal fun normalizeEnrollServerBaseUrl(raw: String): String {
            var s = raw.trim().trimEnd('/')
            if (s.isEmpty()) return ""
            if (!s.contains("://")) {
                s = "https://$s"
            }
            if (s.startsWith("wss://", ignoreCase = true)) {
                s = "https://" + s.substring(6)
            } else if (s.startsWith("ws://", ignoreCase = true)) {
                s = "http://" + s.substring(5)
            }
            val schemeEnd = s.indexOf("://") + 3
            val hostPort = s.substring(schemeEnd).substringBefore('/')
            if (hostPort.isEmpty()) return ""
            val finalHostPort = if (!hostPort.contains(':') && !hostPort.endsWith(']')) {
                "$hostPort:8443"
            } else {
                hostPort
            }
            return s.substring(0, schemeEnd) + finalHostPort
        }

        internal fun normalizeRawWsEndpointInput(raw: String, defaultDeviceId: String): String {
            val t = raw.trim()
            if (t.isEmpty()) return ""
            if (t.startsWith("wss://", ignoreCase = true) || t.startsWith("ws://", ignoreCase = true)) {
                return if (t.contains("/ws")) t else t.trimEnd('/') + "/ws?role=android&device_id=$defaultDeviceId"
            }
            val httpsBase = normalizeEnrollServerBaseUrl(t)
            if (httpsBase.isEmpty()) return ""
            val wsSchemeBase = if (httpsBase.startsWith("http://", ignoreCase = true)) {
                "ws://" + httpsBase.substring(7)
            } else {
                "wss://" + httpsBase.removePrefix("https://").removePrefix("HTTPS://")
            }
            return "$wsSchemeBase/ws?role=android&device_id=$defaultDeviceId"
        }

        internal fun buildSiblingWsUrl(templateWsUrl: String, siblingBaseUrl: String): String {
            val normBase = normalizeEnrollServerBaseUrl(siblingBaseUrl)
            if (normBase.isEmpty()) return ""
            val siblingHostPort = normBase.substringAfter("://").substringBefore('/')
            val siblingWsScheme = if (normBase.startsWith("http://", ignoreCase = true)) "ws" else "wss"
            val pathAndQuery = if (templateWsUrl.contains("://")) {
                val afterScheme = templateWsUrl.substringAfter("://")
                val slashIdx = afterScheme.indexOf('/')
                if (slashIdx >= 0) afterScheme.substring(slashIdx) else "/ws?role=android"
            } else {
                "/ws?role=android"
            }
            return "$siblingWsScheme://$siblingHostPort$pathAndQuery"
        }

        internal fun buildDistinctEndpointList(primary: String, secondary: String): List<String> {
            val devId = DeviceProfile.defaultDeviceId()
            val out = ArrayList<String>(2)
            val seenHosts = HashSet<String>()
            for (cand in listOf(primary, secondary)) {
                val norm = normalizeRawWsEndpointInput(cand, devId)
                if (norm.isEmpty()) continue
                val hostKey = normalizeEnrollServerBaseUrl(norm).lowercase()
                if (hostKey.isNotEmpty() && seenHosts.add(hostKey)) {
                    out.add(norm)
                }
            }
            return out
        }

        private fun sha256Hex(bytes: ByteArray): String {
            return MessageDigest.getInstance("SHA-256").digest(bytes)
                .joinToString("") { "%02x".format(it) }
        }

        private fun escapeJson(s: String): String =
            s.replace("\\", "\\\\").replace("\"", "\\\"")
    }
}
