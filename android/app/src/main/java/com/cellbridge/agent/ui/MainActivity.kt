package com.cellbridge.agent.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.os.Bundle
import android.os.PowerManager
import android.text.InputType
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.debug.Phase0DebugReceiver
import com.cellbridge.agent.hardware.HardwareGuardian
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.io.File

class MainActivity : AppCompatActivity() {

    private lateinit var config: GatewayConfig
    private lateinit var statusText: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        config = GatewayConfig(this)
        requestStandardPermissionsIfNeeded()
        BridgeForegroundService.ensureRunning(this)

        val rootScroll = ScrollView(this)
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val pad = (20 * resources.displayMetrics.density).toInt()
            setPadding(pad, pad, pad, pad)
        }

        val title = TextView(this).apply {
            text = "CellBridge PHB110 Gateway"
            textSize = 22f
            typeface = Typeface.DEFAULT_BOLD
        }
        container.addView(title)

        statusText = TextView(this).apply {
            textSize = 13f
            typeface = Typeface.MONOSPACE
            setPadding(0, 24, 0, 24)
        }
        container.addView(statusText)

        val wsInput = EditText(this).apply {
            hint = "wss://your-server:8443/ws?role=android&device_id=phb110"
            setText(config.serverWsUrl)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        }
        container.addView(label("Server TLS 1.3 WebSocket URL"))
        container.addView(wsInput)

        val tokenInput = EditText(this).apply {
            hint = "Optional Bearer Token (when over WireGuard)"
            setText(config.bearerToken)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
        }
        container.addView(label("Device Bearer Token"))
        container.addView(tokenInput)

        val caPemInput = EditText(this).apply {
            hint = "Optional Root CA PEM (-----BEGIN CERTIFICATE-----)"
            setText(config.caCertPem)
            maxLines = 4
        }
        container.addView(label("mTLS Root CA PEM"))
        container.addView(caPemInput)

        val clientCertInput = EditText(this).apply {
            hint = "Optional Android Client Cert PEM"
            setText(config.clientCertPem)
            maxLines = 4
        }
        container.addView(label("mTLS Client Certificate PEM"))
        container.addView(clientCertInput)

        val clientKeyInput = EditText(this).apply {
            hint = "Optional Android Client PKCS#8 Private Key PEM"
            setText(config.clientKeyPem)
            maxLines = 4
        }
        container.addView(label("mTLS Client Private Key PEM"))
        container.addView(clientKeyInput)

        val chargeCheck = CheckBox(this).apply {
            text = "Enable Oplus Smart Charge Lock (45% - 55%, 42°C cutoff)"
            isChecked = config.chargeLimitEnabled
        }
        container.addView(chargeCheck)

        val saveBtn = Button(this).apply {
            text = "Save Configuration & Reconnect"
            setOnClickListener {
                config.serverWsUrl = wsInput.text.toString()
                config.bearerToken = tokenInput.text.toString()
                config.caCertPem = caPemInput.text.toString()
                config.clientCertPem = clientCertInput.text.toString()
                config.clientKeyPem = clientKeyInput.text.toString()
                config.chargeLimitEnabled = chargeCheck.isChecked
                BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                refreshDiagnostics()
                Toast.makeText(this@MainActivity, "Saved & reconnecting", Toast.LENGTH_SHORT).show()
            }
        }
        container.addView(saveBtn)

        val phase0DialBtn = Button(this).apply {
            text = "Phase 0: Dial 10086 on SIM1"
            setOnClickListener {
                sendBroadcast(
                    Intent(this@MainActivity, Phase0DebugReceiver::class.java).apply {
                        action = Phase0DebugReceiver.ACTION_PHASE0_DIAL
                        putExtra("number", "10086")
                        putExtra("slot", 0)
                    }
                )
            }
        }
        container.addView(phase0DialBtn)

        val phase0ProbeBtn = Button(this).apply {
            text = "Phase 0: Start 15s Digital Audio WAV Probe"
            setOnClickListener {
                sendBroadcast(
                    Intent(this@MainActivity, Phase0DebugReceiver::class.java).apply {
                        action = Phase0DebugReceiver.ACTION_PHASE0_AUDIO_PROBE
                        putExtra("duration_sec", 15)
                    }
                )
            }
        }
        container.addView(phase0ProbeBtn)

        val refreshBtn = Button(this).apply {
            text = "Refresh Hardware & Privilege Diagnostics"
            setOnClickListener { refreshDiagnostics() }
        }
        container.addView(refreshBtn)

        rootScroll.addView(container)
        setContentView(rootScroll)
        refreshDiagnostics()
    }

    private fun label(textStr: String): TextView = TextView(this).apply {
        text = textStr
        typeface = Typeface.DEFAULT_BOLD
        setPadding(0, 16, 0, 4)
    }

    private fun refreshDiagnostics() {
        val pm = getSystemService(PowerManager::class.java)
        val dozeWhitelisted = pm.isIgnoringBatteryOptimizations(packageName)
        val audioPerm = checkSelfPermission("android.permission.CALL_AUDIO_INTERCEPTION") ==
            PackageManager.PERMISSION_GRANTED
        val incallPerm = checkSelfPermission("android.permission.CONTROL_INCALL_EXPERIENCE") ==
            PackageManager.PERMISSION_GRANTED
        val chgNodeExists = File(HardwareGuardian.PRIMARY_OPLUS_CHG_NODE).exists() ||
            File(HardwareGuardian.FALLBACK_OPLUS_CHG_NODE).exists()
        val sims = runCatching { DualSimTelecomController(this).listActiveSimAccounts() }
            .getOrDefault(emptyList())
        val wsOnline = BridgeForegroundService.instance?.isSignalingOnline() == true

        statusText.text = buildString {
            appendLine("Relay WebSocket     : ${if (wsOnline) "CONNECTED" else "DISCONNECTED"}")
            appendLine("HiddenApiBypass     : ${CellBridgeApplication.hiddenApiUnlocked}")
            appendLine("CALL_AUDIO_INTERCEPT: $audioPerm (priv-app)")
            appendLine("CONTROL_INCALL_EXP  : $incallPerm (priv-app)")
            appendLine("Doze Whitelisted    : $dozeWhitelisted")
            appendLine("Oplus Chg Node      : $chgNodeExists")
            appendLine("Audio Strategy      : ${config.preferredAudioStrategy}")
            appendLine("Detected SIMs       : ${sims.size}")
            for (s in sims) {
                appendLine("  - ${s.simLabel} (subId=${s.subId}) ${s.phoneNumber}")
            }
        }
    }

    private fun requestStandardPermissionsIfNeeded() {
        val perms = arrayOf(
            Manifest.permission.READ_PHONE_STATE,
            Manifest.permission.READ_PHONE_NUMBERS,
            Manifest.permission.CALL_PHONE,
            Manifest.permission.ANSWER_PHONE_CALLS,
            Manifest.permission.READ_CALL_LOG,
            Manifest.permission.RECEIVE_SMS,
            Manifest.permission.SEND_SMS,
            Manifest.permission.READ_SMS,
            Manifest.permission.RECORD_AUDIO,
            Manifest.permission.POST_NOTIFICATIONS
        )
        val missing = perms.filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isNotEmpty()) {
            ActivityCompat.requestPermissions(this, missing.toTypedArray(), 100)
        }
    }
}
