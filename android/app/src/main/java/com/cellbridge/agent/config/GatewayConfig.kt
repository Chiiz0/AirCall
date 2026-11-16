package com.cellbridge.agent.config

import android.content.Context
import android.content.SharedPreferences

/**
 * Direct-Boot aware configuration store so OnePlus 11 (PHB110) reconnects automatically
 * after unattended power loss or reboot before lockscreen PIN entry.
 */
class GatewayConfig(context: Context) {

    private val prefs: SharedPreferences = context
        .createDeviceProtectedStorageContext()
        .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var serverWsUrl: String
        get() = prefs.getString(KEY_SERVER_WS_URL, "wss://127.0.0.1:8443/ws?role=android&device_id=phb110") ?: ""
        set(value) = prefs.edit().putString(KEY_SERVER_WS_URL, value.trim()).apply()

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

    var sampleRateHz: Int
        get() = prefs.getInt(KEY_SAMPLE_RATE_HZ, 48000)
        set(value) = prefs.edit().putInt(KEY_SAMPLE_RATE_HZ, value).apply()

    companion object {
        private const val PREFS_NAME = "cellbridge_gateway_cfg"
        private const val KEY_SERVER_WS_URL = "server_ws_url"
        private const val KEY_BEARER_TOKEN = "bearer_token"
        private const val KEY_CA_CERT_PEM = "ca_cert_pem"
        private const val KEY_CLIENT_CERT_PEM = "client_cert_pem"
        private const val KEY_CLIENT_KEY_PEM = "client_key_pem"
        private const val KEY_AUDIO_STRATEGY = "preferred_audio_strategy"
        private const val KEY_CHARGE_LIMIT_ENABLED = "charge_limit_enabled"
        private const val KEY_SAMPLE_RATE_HZ = "sample_rate_hz"

        const val STRATEGY_AUTO = "AUTO"
        const val STRATEGY_CALL_REDIRECT = "MODE_CALL_REDIRECT"
        const val STRATEGY_TELEPHONY_DEVICE = "TYPE_TELEPHONY"
    }
}
