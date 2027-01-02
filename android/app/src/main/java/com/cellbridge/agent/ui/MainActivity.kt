package com.cellbridge.agent.ui

import android.Manifest
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.text.InputType
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.widget.doAfterTextChanged
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.config.QuietGatewaySettings
import com.cellbridge.agent.config.RelayNodeDisplay
import com.cellbridge.agent.hardware.ChargeControlCatalog
import com.cellbridge.agent.hardware.DeviceProfile
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.shield.CallShieldEngine
import com.cellbridge.agent.shield.OemHarassmentSyncBridge
import com.cellbridge.agent.telecom.DualSimTelecomController
import com.cellbridge.agent.telecom.HeadlessDialerController
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : AppCompatActivity() {

    private lateinit var config: GatewayConfig
    private lateinit var statusText: TextView
    private lateinit var headlessDialerCheck: CheckBox
    private lateinit var quietSettingsButton: Button
    private val quietSettings by lazy { QuietGatewaySettings(this) }
    private val chinese get() = resources.configuration.locales[0].language == "zh"
    private var syncInputsCallback: (() -> Unit)? = null
    private var lastProbeSummary: String = ""
    private var lastHealthSummary: String = ""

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
            text = "AirCall Android Gateway"
            textSize = 22f
            typeface = Typeface.DEFAULT_BOLD
        }
        container.addView(title)

        val subTitle = TextView(this).apply {
            text = "${DeviceProfile.displayModelLabel()} · ${DeviceProfile.displayOsAndSocSummary()}"
            textSize = 13f
            setPadding(0, 6, 0, 0)
        }
        container.addView(subTitle)

        quietSettingsButton = Button(this).apply {
            text = if (chinese) "专用网关模式" else "Dedicated gateway mode"
            isAllCaps = false
            setOnClickListener { showQuietSettings() }
        }
        if (quietSettings.hasCallVibration || quietSettings.enabled || quietSettings.needsRestore) {
            container.addView(quietSettingsButton)
        }

        statusText = TextView(this).apply {
            textSize = 13f
            typeface = Typeface.MONOSPACE
            setPadding(0, 24, 0, 24)
        }
        container.addView(statusText)

        // Zero-ADB Quick OTA Pairing Section (for users installing APK/Magisk zip from GitHub Releases)
        val enrollServerInput = EditText(this).apply {
            hint = "https://your-server-ip:8443  (or paste cellbridge://enroll?...)"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        }
        val enrollCodeInput = EditText(this).apply {
            hint = "CB-XXXX-XXXX-XXXX-XXXX"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
        }
        val enrollBtn = Button(this).apply {
            text = "One-Tap Pair & Mint Dedicated mTLS Cert"
        }
        val testHealthBtn = Button(this).apply {
            text = "Test Server TLS 1.3 Health (/healthz)"
        }
        container.addView(label("Quick Pair with Self-Hosted Server (No ADB Needed)"))
        container.addView(enrollServerInput)
        container.addView(enrollCodeInput)
        container.addView(enrollBtn)
        container.addView(testHealthBtn)

        fun addNodeInput(index: Int, endpoint: String): EditText {
            val title = label("")
            container.addView(title)
            val input = EditText(this).apply {
                hint = "wss://server.example:8443/ws?role=android" + if (index == 2) " (optional)" else ""
                inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
                doAfterTextChanged { value ->
                    title.text = RelayNodeDisplay(value.toString()).inputLabel(index)
                }
                setText(endpoint)
            }
            container.addView(input)
            return input
        }
        val wsInput = addNodeInput(1, config.serverWsUrl)
        val secondaryWsInput = addNodeInput(2, config.secondaryServerWsUrl)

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
            text = "Enable Smart Battery Charge Lock (45% - 55%, 42°C cutoff)"
            isChecked = config.chargeLimitEnabled
        }
        container.addView(chargeCheck)

        headlessDialerCheck = CheckBox(this).apply {
            text = if (chinese) "使用 AirCall 作为默认电话应用，减少通话界面弹出" else "Use AirCall as the background dialer"
            setOnClickListener {
                val enabled = isChecked
                config.headlessBackgroundCallMode = enabled
                if (enabled) {
                    val cur = HeadlessDialerController.currentDefaultDialer(this@MainActivity)
                    if (cur.isNotBlank() && cur != packageName) {
                        config.previousOemDialerPkg = cur
                    }
                    CoroutineScope(Dispatchers.Main).launch {
                        val rootOk = withContext(Dispatchers.IO) {
                            HeadlessDialerController.enableHeadlessModeViaRootIfAvailable(this@MainActivity)
                        }
                        if (!rootOk) {
                            HeadlessDialerController.buildRoleRequestIntent(this@MainActivity)?.let { roleIntent ->
                                @Suppress("DEPRECATION")
                                startActivityForResult(roleIntent, 201)
                            }
                        }
                        refreshDiagnostics()
                    }
                } else {
                    CoroutineScope(Dispatchers.Main).launch {
                        val restored = withContext(Dispatchers.IO) {
                            HeadlessDialerController.restoreStockOemDialerViaRoot(
                                this@MainActivity,
                                config.previousOemDialerPkg
                            )
                        }
                        if (!restored) {
                            runCatching { startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)) }
                        }
                        refreshDiagnostics()
                    }
                }
            }
        }
        container.addView(headlessDialerCheck)

        val callShieldCheck = CheckBox(this).apply {
            text = "Enable Universal System Call Shield (Cross-ROM Anti-Spam)"
            isChecked = CallShieldEngine.loadPolicy(this@MainActivity).enabled
            setOnCheckedChangeListener { _, enabled ->
                CoroutineScope(Dispatchers.Main).launch {
                    val updated = withContext(Dispatchers.IO) {
                        CallShieldEngine.ensureSystemCallScreeningRole(this@MainActivity)
                        CallShieldEngine.setLocalMasterEnabled(this@MainActivity, enabled)
                    }
                    BridgeForegroundService.instance?.pushLocalShieldPolicyUpdate(updated)
                    refreshDiagnostics()
                }
            }
        }
        container.addView(callShieldCheck)

        val customChgNodeInput = EditText(this).apply {
            hint = "Auto-detect OEM sysfs, or override: /sys/path/node:enableVal:disableVal"
            setText(config.customChargeNodeSpec)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        }
        container.addView(label("Optional Custom Charge Sysfs Override"))
        container.addView(customChgNodeInput)

        fun syncInputsFromConfig() {
            wsInput.setText(config.serverWsUrl)
            secondaryWsInput.setText(config.secondaryServerWsUrl)
            tokenInput.setText(config.bearerToken)
            caPemInput.setText(config.caCertPem)
            clientCertInput.setText(config.clientCertPem)
            clientKeyInput.setText(config.clientKeyPem)
            chargeCheck.isChecked = config.chargeLimitEnabled
            customChgNodeInput.setText(config.customChargeNodeSpec)
        }
        syncInputsCallback = ::syncInputsFromConfig

        enrollBtn.setOnClickListener {
            val srvText = enrollServerInput.text.toString()
            val codeText = enrollCodeInput.text.toString()
            enrollBtn.isEnabled = false
            CoroutineScope(Dispatchers.Main).launch {
                val res = withContext(Dispatchers.IO) {
                    config.enrollOverHttps(srvText, codeText)
                }
                enrollBtn.isEnabled = true
                res.onSuccess { wsUrl ->
                    syncInputsFromConfig()
                    BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                    refreshDiagnostics()
                    Toast.makeText(this@MainActivity, "Paired with ${RelayNodeDisplay(wsUrl).summary()}", Toast.LENGTH_LONG).show()
                }.onFailure { err ->
                    Toast.makeText(this@MainActivity, err.message ?: "Pairing failed", Toast.LENGTH_LONG).show()
                }
            }
        }

        testHealthBtn.setOnClickListener {
            val targetUrl = enrollServerInput.text.toString().ifBlank { wsInput.text.toString() }
            testHealthBtn.isEnabled = false
            CoroutineScope(Dispatchers.Main).launch {
                val res = withContext(Dispatchers.IO) {
                    config.probeServerHealth(targetUrl)
                }
                testHealthBtn.isEnabled = true
                res.onSuccess { summary ->
                    lastHealthSummary = summary
                    refreshDiagnostics()
                    Toast.makeText(this@MainActivity, summary, Toast.LENGTH_LONG).show()
                }.onFailure { err ->
                    lastHealthSummary = "FAIL: ${err.message}"
                    refreshDiagnostics()
                    Toast.makeText(this@MainActivity, "Health check failed: ${err.message}", Toast.LENGTH_LONG).show()
                }
            }
        }

        val importFileBtn = Button(this).apply {
            text = "One-Tap Import /data/local/tmp/android-provision.json"
            setOnClickListener {
                if (config.loadFromProvisionFile()) {
                    syncInputsFromConfig()
                    BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                    refreshDiagnostics()
                    Toast.makeText(this@MainActivity, "Provisioned mTLS & WSS from file!", Toast.LENGTH_SHORT).show()
                } else {
                    Toast.makeText(this@MainActivity, "File not found: /data/local/tmp/android-provision.json", Toast.LENGTH_LONG).show()
                }
            }
        }
        container.addView(importFileBtn)

        val importClipBtn = Button(this).apply {
            text = "One-Tap Pair from Clipboard (cellbridge://enroll or JSON)"
            setOnClickListener {
                val cm = getSystemService(ClipboardManager::class.java)
                val clipText = cm?.primaryClip?.getItemAt(0)?.coerceToText(this@MainActivity)?.toString().orEmpty()
                if (GatewayConfig.extractEmbeddedEnrollLink(clipText) != null) {
                    isEnabled = false
                    CoroutineScope(Dispatchers.Main).launch {
                        val res = withContext(Dispatchers.IO) {
                            config.enrollOverHttps(clipText)
                        }
                        isEnabled = true
                        res.onSuccess { wsUrl ->
                            syncInputsFromConfig()
                            BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                            refreshDiagnostics()
                            Toast.makeText(this@MainActivity, "Paired with ${RelayNodeDisplay(wsUrl).summary()}", Toast.LENGTH_LONG).show()
                        }.onFailure { err ->
                            Toast.makeText(this@MainActivity, err.message ?: "Clipboard pairing failed", Toast.LENGTH_LONG).show()
                        }
                    }
                    return@setOnClickListener
                }
                if (config.applyProvisioningJson(clipText)) {
                    syncInputsFromConfig()
                    BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                    refreshDiagnostics()
                    Toast.makeText(this@MainActivity, "Imported mTLS bundle from clipboard!", Toast.LENGTH_SHORT).show()
                } else {
                    Toast.makeText(this@MainActivity, "Clipboard does not contain cellbridge://enroll link or android-provision.json", Toast.LENGTH_LONG).show()
                }
            }
        }
        container.addView(importClipBtn)

        val saveBtn = Button(this).apply {
            text = "Save Configuration & Reconnect"
            setOnClickListener {
                config.serverWsUrl = wsInput.text.toString()
                config.secondaryServerWsUrl = secondaryWsInput.text.toString()
                config.bearerToken = tokenInput.text.toString()
                config.caCertPem = caPemInput.text.toString()
                config.clientCertPem = clientCertInput.text.toString()
                config.clientKeyPem = clientKeyInput.text.toString()
                config.chargeLimitEnabled = chargeCheck.isChecked
                config.customChargeNodeSpec = customChgNodeInput.text.toString()
                BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                refreshDiagnostics()
                Toast.makeText(this@MainActivity, "Saved & reconnecting", Toast.LENGTH_SHORT).show()
            }
        }
        container.addView(saveBtn)

        val phase0DialBtn = Button(this).apply {
            text = "Phase 0: Dial 10086 on SIM1"
            setOnClickListener {
                val ok = DualSimTelecomController(this@MainActivity).placeOutgoingCall("10086", slotIndex = 0)
                Toast.makeText(this@MainActivity, if (ok) "Dialing 10086 on SIM1..." else "placeCall failed", Toast.LENGTH_SHORT).show()
            }
        }
        container.addView(phase0DialBtn)

        val phase0ProbeBtn = Button(this).apply {
            text = "Phase 0: Start 15s Digital Audio WAV Probe"
            setOnClickListener {
                val engine = BridgeForegroundService.instance?.getAudioEngine()
                if (engine == null) {
                    Toast.makeText(this@MainActivity, "Foreground service starting; try again in 1s", Toast.LENGTH_SHORT).show()
                    return@setOnClickListener
                }
                lastProbeSummary = "Running 15s digital audio probe -> /data/local/tmp/downlink.wav ..."
                refreshDiagnostics()
                engine.startPhase0WavProbe(durationSec = 15) { ok, summary ->
                    runOnUiThread {
                        lastProbeSummary = "[${if (ok) "PASS" else "FAIL"}] $summary"
                        refreshDiagnostics()
                    }
                }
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
        handleIncomingEnrollIntent(intent) {
            syncInputsFromConfig()
            refreshDiagnostics()
        }
    }

    override fun onResume() {
        super.onResume()
        refreshDiagnostics()
        if (quietSettings.enabled) CoroutineScope(Dispatchers.IO).launch {
            BridgeForegroundService.instance?.checkDisplayAccess()
            if (quietSettings.inboxMuted == false) quietSettings.syncInbox()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingEnrollIntent(intent) {
            syncInputsCallback?.invoke()
            refreshDiagnostics()
        }
    }

    private fun handleIncomingEnrollIntent(intent: Intent?, onEnrolled: () -> Unit) {
        val dataUri = intent?.dataString ?: return
        if (!dataUri.startsWith("cellbridge://enroll", ignoreCase = true)) return
        CoroutineScope(Dispatchers.Main).launch {
            val res = withContext(Dispatchers.IO) {
                config.enrollOverHttps(dataUri)
            }
            res.onSuccess {
                BridgeForegroundService.ensureRunning(this@MainActivity, reloadConfig = true)
                onEnrolled()
                Toast.makeText(this@MainActivity, "One-tap enrollment succeeded!", Toast.LENGTH_LONG).show()
            }.onFailure { err ->
                Toast.makeText(this@MainActivity, "Enrollment failed: ${err.message}", Toast.LENGTH_LONG).show()
            }
        }
    }

    private fun label(textStr: String): TextView = TextView(this).apply {
        text = textStr
        typeface = Typeface.DEFAULT_BOLD
        setPadding(0, 16, 0, 4)
    }

    private fun showQuietSettings() {
        val zh = chinese
        val active = quietSettings.enabled
        val restoring = active || quietSettings.needsRestore
        val access = when (BridgeForegroundService.instance?.displayAccessReady()) {
            true -> if (zh) "已验证" else "Verified"
            false -> if (zh) "未通过，请检查 AirCall 的超级用户授权" else "Check superuser access for AirCall"
            null -> if (zh) "待检测" else "Pending"
        }
        val state = if (active) (if (zh) "已开启" else "On") else (if (zh) "已关闭" else "Off")
        val vibration = when (quietSettings.vibration()) {
            null -> if (zh) "请查看系统设置" else "Check system settings"
            0 -> if (zh) "关" else "Off"
            else -> if (zh) "开" else "On"
        }
        val inbox = when (quietSettings.inboxMuted) {
            true -> if (zh) "已隐藏" else "Hidden"
            false -> if (zh) "未隐藏，请检查权限或系统短信设置" else "Check root and system Messages settings"
            null -> if (zh) "待检测" else "Pending"
        }
        val action = when {
            active -> if (zh) "关闭并恢复" else "Turn off and restore"
            restoring -> if (zh) "重试恢复" else "Retry restore"
            else -> if (zh) "开启" else "Turn on"
        }
        AlertDialog.Builder(this)
            .setTitle("${quietSettingsButton.text} · $state")
            .setMessage(buildString {
                if (zh) {
                    appendLine("对方接通或挂断时振动  ·  $vibration")
                    if (active) appendLine("网关控制所需的 root 权限  ·  $access\n本机短信通知  ·  $inbox")
                    appendLine()
                    append("在 iPhone 上接听、拨号和管理短信已读状态。一加保留短信，隐藏「信息通知」并关闭接挂振动。中继确认后，若会话未读均已转发，本机将会话标为已读并清除角标。关闭模式时恢复提醒设置，已读状态不回退。\n\n需要 root 控制听筒、短信提醒和熄屏。来电从振铃起保护听筒和麦克风，无法验证静音时会中止转接。普通电话从来电或拨号阶段尝试阻止挂断亮屏，若系统仍唤醒锁屏，则核实来源后恢复熄屏。仍可能短暂亮屏并显示系统隐私提示。")
                } else {
                    appendLine("Vibrate on answer or disconnect  ·  $vibration")
                    if (active) appendLine("Gateway root access  ·  $access\nLocal SMS notifications  ·  $inbox")
                    appendLine()
                    append("Use your iPhone for calls and SMS read status. Root hides local Messages alerts until you turn this mode off. SMS stays on the phone. Messages marks a thread read and clears its badge once all unread SMS have relay receipts. Turning off gateway mode does not undo these reads. Root also controls the receiver. Incoming calls mute the receiver and microphone from ringing until disconnect. If isolation cannot be verified, forwarding stops. This mode also turns off answer and disconnect vibration system-wide. Turning it off restores the previous vibration setting unless you changed it. On OnePlus 11, AirCall requests a quiet disconnect from ringing or dialing onward. If Telecom wakes a locked screen, AirCall checks the source before restoring sleep. Brief wakes and privacy indicators may still occur.")
                }
            })
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(action) { _, _ -> editQuietSettings(!restoring) }
            .show()
    }

    private fun editQuietSettings(enable: Boolean) {
        quietSettingsButton.isEnabled = false
        CoroutineScope(Dispatchers.Main).launch {
            val ok = withContext(Dispatchers.IO) {
                val vibrationOk = quietSettings.setEnabled(enable)
                if (quietSettings.enabled) BridgeForegroundService.instance?.checkDisplayAccess()
                quietSettings.syncInbox() && vibrationOk
            }
            if (isFinishing || isDestroyed) return@launch
            quietSettingsButton.isEnabled = true
            refreshDiagnostics()
            if (ok) {
                Toast.makeText(this@MainActivity, if (chinese) "设置已验证" else "Settings verified", Toast.LENGTH_SHORT).show()
            } else {
                AlertDialog.Builder(this@MainActivity)
                    .setTitle(quietSettingsButton.text)
                    .setMessage(if (chinese) "部分设置尚未验证，请检查超级用户权限、系统电话振动和短信通知设置。" else
                        "Some settings could not be verified. Check root access, call vibration and Messages notifications.")
                    .setPositiveButton(android.R.string.ok, null)
                    .setNeutralButton(if (chinese) "系统设置" else "Settings") { _, _ ->
                        runCatching { startActivity(Intent(Settings.ACTION_SETTINGS)) }
                    }
                    .show()
            }
        }
    }

    private fun refreshDiagnostics() {
        val pm = getSystemService(PowerManager::class.java)
        val dozeWhitelisted = pm.isIgnoringBatteryOptimizations(packageName)
        val audioPerm = checkSelfPermission("android.permission.CALL_AUDIO_INTERCEPTION") ==
            PackageManager.PERMISSION_GRANTED
        val incallPerm = checkSelfPermission("android.permission.CONTROL_INCALL_EXPERIENCE") ==
            PackageManager.PERMISSION_GRANTED
        val chgSwitch = ChargeControlCatalog.resolveSwitch(config.customChargeNodeSpec) { File(it).exists() }
        val sims = runCatching { DualSimTelecomController(this).listActiveSimAccounts() }
            .getOrDefault(emptyList())
        val wsOnline = BridgeForegroundService.instance?.isSignalingOnline() == true
        val wsRtt = BridgeForegroundService.instance?.getSignalingRttMs()
        val activeNode = BridgeForegroundService.instance?.getActiveRelayNodeSummary().orEmpty()
        val configuredNodeCount = config.configuredWsEndpoints().size
        val headlessActive = HeadlessDialerController.isCellBridgeDefaultDialer(this)
        headlessDialerCheck.isChecked = headlessActive
        val curDialer = HeadlessDialerController.currentDefaultDialer(this)
        val screeningHeld = CallShieldEngine.isCallScreeningRoleHeld(this)
        val shieldPol = CallShieldEngine.loadPolicy(this)
        val colorOsSync = OemHarassmentSyncBridge.isColorOsHarassmentAvailable(this)

        statusText.text = buildString {
            appendLine("Device / SoC        : ${DeviceProfile.displayModelLabel()} (${DeviceProfile.socModel.ifBlank { "SoC" }})")
            appendLine("Device ID           : ${DeviceProfile.defaultDeviceId()}")
            appendLine("ROM Family          : ${DeviceProfile.romFamily}")
            appendLine("Relay WebSocket     : ${if (wsOnline) "CONNECTED" + (wsRtt?.let { " (${it} ms)" } ?: "") else "DISCONNECTED"}")
            appendLine("Connected Node      : ${activeNode.takeIf { wsOnline && it.isNotBlank() } ?: "—"} ($configuredNodeCount configured)")
            appendLine("mTLS Client Cert    : ${config.clientCertPem.isNotBlank()}")
            appendLine("Dedicated Gateway   : ${if (quietSettings.enabled) "ON" else "OFF"}")
            appendLine("Background Call Mode: ${if (headlessActive) "AirCall (background dialer)" else "OEM UI ($curDialer)"}")
            appendLine("System Call Shield  : ${if (shieldPol.enabled) "ON" else "OFF"} (ROLE_CALL_SCREENING=$screeningHeld)")
            appendLine("OEM Rule Live Sync  : ${if (colorOsSync) "ColorOS BlackListApp 2-Way Live Sync" else "AOSP BlockedNumber Live Sync"}")
            appendLine("HiddenApiBypass     : ${CellBridgeApplication.hiddenApiUnlocked}")
            appendLine("CALL_AUDIO_INTERCEPT: $audioPerm (priv-app)")
            appendLine("CONTROL_INCALL_EXP  : $incallPerm (priv-app)")
            appendLine("Doze Whitelisted    : $dozeWhitelisted")
            appendLine("Charge Control Node : ${chgSwitch?.let { "${it.vendorProfile} (${it.sysfsPath})" } ?: "UNSUPPORTED (42°C alert active)"}")
            appendLine("Audio Strategy      : ${config.preferredAudioStrategy}")
            appendLine("Detected SIMs       : ${sims.size}")
            for (s in sims) {
                appendLine("  - ${s.simLabel} (subId=${s.subId}) ${s.phoneNumber}")
            }
            if (lastHealthSummary.isNotBlank()) {
                appendLine("Health Probe        : $lastHealthSummary")
            }
            if (lastProbeSummary.isNotBlank()) {
                appendLine("Phase 0 Probe       : $lastProbeSummary")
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
