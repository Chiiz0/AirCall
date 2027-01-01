# AirCall (CellBridge) — Engineering Constraints & Agent Architecture Guide

> **Target Hardware Baseline**: Universal Rooted Android 13+ Smartphones (MinSDK 33 — OnePlus/OPPO/Realme, Google Pixel, Xiaomi/Redmi/POCO, Samsung Galaxy, vivo/iQOO, Honor, Nothing/Sony/ASUS/Motorola/LineageOS across Qualcomm Snapdragon, MediaTek Dimensity, Google Tensor & Samsung Exynos) ↔ Self-Hosted Go Relay (`cellbridge-server`) ↔ iPhone (`iOS 17.4+`, China `CH/A` & Global SKUs).

All coding agents (Claude Code, Codex, Cursor, Antigravity) modifying this repository **MUST** obey the hardware facts and protocol invariants documented below before writing or refactoring any code.

---

## 1. Non-Negotiable Hardware & OS Redlines

### 1.1 Cross-SoC Android 13+ Digital Call Audio — NEVER Use `tinymix`
- **FORBIDDEN**: Legacy `tinyalsa` mixer commands (`tinymix`, `Incall_Music Audio Mixer MultiMedia1`, `Voc_Rec_DL`, ALSA PCM card scraping). Modern Qualcomm AudioReach (`SM8550`+), MediaTek Dimensity, Google Tensor, and Samsung Exynos HALs do not expose legacy `tinyalsa` incall controls.
- **REQUIRED 3-TIER ARCHITECTURE (`android/app/.../audio/`)**:
  - Unlock hidden framework APIs at process startup (`Application.attachBaseContext`) via `org.lsposed.hiddenapibypass:hiddenapibypass`.
  - Negotiate sample rates across `48000Hz`, `32000Hz`, `16000Hz`, and `8000Hz` (`PCM_16BIT`, `MONO`, exact `20ms` frames) with automatic resampling (including continuous low-pass anti-aliasing downsampling on `48kHz -> 32/16/8kHz` uplink) to WebRTC's `48000Hz` Opus pipeline.
  - **Strategy A (Primary — Android 13+ Call Redirection `MODE_CALL_REDIRECT`)**:
    1. Require `android.permission.CALL_AUDIO_INTERCEPTION`, `MODIFY_AUDIO_ROUTING`, `CAPTURE_AUDIO_OUTPUT`, and `CAPTURE_VOICE_COMMUNICATION_OUTPUT` via `/system/priv-app` whitelist.
    2. Invoke `AudioAttributes.Builder.setForCallRedirection()` reflectively on both downlink `AudioRecord` (`VOICE_DOWNLINK`; never mix `VOICE_CALL` into live full-duplex WebRTC bridging as it loops back injected uplink — reserve `VOICE_CALL` strictly for standalone Phase 0 probes) and uplink `AudioTrack` (`USAGE_VOICE_COMMUNICATION`).
    3. Set `audioManager.mode = 5` (`AudioManager.MODE_CALL_REDIRECT`), disconnecting physical earpiece and physical microphone patches; isolate UID `1000` Telecom signaling ringback tones into `REMOTE_SUBMIX` via `TelecomRingbackRoute`; always restore `MODE_NORMAL` in `finally`.
  - **Strategy B (Automatic Hot-Swap Fallback — `TYPE_TELEPHONY` Direct Routing)**:
    - If vendor firmware rejects `MODE_CALL_REDIRECT` or produces stalled/zero-energy reads, bind `AudioTrack` to `AudioDeviceInfo.TYPE_TELEPHONY` output, capture `VOICE_DOWNLINK` (or `VOICE_RECOGNITION` bound strictly to `telephonyIn`), and mute physical voice stream + handset mic before releasing Mode 5.
  - **Strategy C (Vendor ROM Compatibility — `INCALL_REDIRECT_COMPAT`)**:
    - For heavily customized OEM ROMs whose Java `AudioManager.setMode(5)` wrapper blocks `MODE_CALL_REDIRECT` while native `AudioPolicyManager` still honors `setForCallRedirection()`, open redirection streams under `MODE_IN_CALL` while muting physical speaker & microphone.
  - **WebRTC Audio Processing**: Disable software & hardware **AEC** and **NS** on Android `JavaAudioDeviceModule` (`setUseHardwareAcousticEchoCanceler(false)`, `setUseHardwareNoiseSuppressor(false)`). Pure digital capture has zero acoustic echo; disabling AEC preserves full-duplex double-talk clarity.

### 1.2 Multi-OEM Anti-Freeze, Polarity-Aware Charge Bypass & Persistence
- **Universal Magisk / KernelSU / APatch Priv-App Module (`android/magisk-module/`)**:
  - Mount APK at `/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk` with `/system/etc/permissions/privapp-permissions-com.cellbridge.agent.xml`.
  - Keep base `sepolicy.rule` strictly limited to universal AOSP SELinux types (`sysfs`, `sysfs_batteryinfo`) and append vendor-specific types (such as `sysfs_oplus_chg`) dynamically in `customize.sh` only when detected on the device.
  - Exempt from Doze (`dumpsys deviceidle whitelist`), App Standby (`am set-standby-bucket active`), and OEM background killers (ColorOS `OplusHansManager`, Xiaomi HyperOS/MIUI `Millet`/`PowerKeeper`/`AUTO_START`, Samsung `Freecess`, vivo `ABE`).
- **Multi-OEM Polarity-Aware Battery Charge Bypass (`ChargeControlCatalog` in `HardwareGuardian`)**:
  - Auto-probe vendor sysfs switches with exact polarity (`1`/`0` for `oplus_chg/.../mmi_charging_enable`, `charging_enabled`, `enable_charger`; inverted `0`/`1` for Xiaomi/QCOM `input_suspend`, Google Pixel `charge_disable`, Samsung `batt_slate_mode` / `store_mode`), plus optional user override `/sys/path/node:enableVal:disableVal`.
  - Hysteresis loop (60s interval): `>= 55%` suspend charging, `<= 45%` and `< 40°C` resume charging, `>= 42.0°C` immediate cutoff + Time-Sensitive APNs thermal alert (falls back cleanly to `UNSUPPORTED` + thermal alert on kernels without a charge switch).
- **Baseband Self-Healing Watchdog & Multi-OEM Dual-SIM / eSIM**:
  - Monitor per-SIM `TelephonyCallback.ServiceStateListener` & `ImsMmTelManager`; after `>= 180s` continuous outage, cycle airplane mode via root shell (`cmd connectivity airplane-mode` with `settings` fallback).
  - Match `PhoneAccountHandle` across `subId`, `handle.id`, and `ICCID` (for Samsung OneUI / Xiaomi / Pixel eSIM), and use `sendTextMessage` for 1-part SMS vs `sendMultipartTextMessage` for multi-part SMS.
- **OTP SMS Anti-Blocking**:
  - Combine max-priority (`2147483647`) `SMS_RECEIVED` + `WAP_PUSH_RECEIVED` / Class-0 receivers with a `content://sms` `ContentObserver` deduplicated over `[normalized_sender, sha256(body), +/-5s_sliding_window]`.

### 1.3 Pure Go + WebRTC Stack (Zero SIP / Asterisk / coturn)
- **Control Plane & Cluster Federation**: Single TLS 1.3 WebSocket (`/ws`) supporting binary Protobuf (`proto/cellbridge/v1/bridge.proto`) and canonical typed JSON Envelope (`seq`, `ack`, `msg_id`, `type`) with per-device ECDSA P-256 mTLS / device-key auth for Android, Ed25519-signed JWT auth for iOS, optional active-active CN ↔ Global mTLS federation (`/ws/peer`), and pre-PushKit Universal Call Shield screening (`SPAM_INTERCEPTED`).
- **Media Plane & Single-Port Mux**: `pion/webrtc/v4` zero-transcode RTP Track relay (`TrackRemote` → `TrackLocalStaticRTP`, `audio/opus` `48000/2`, `minptime=10;useinbandfec=1;usedtx=1`, 20ms frames) multiplexed over a single UDP port (`3479/udp` via `ICEUDPMux`), RFC 4571 WebRTC ICE-TCP non-destructively demultiplexed on `:8443/tcp` (`SplitSinglePortTCP`), plus embedded `pion/turn/v4` on UDP `3478` (`49152-49252/udp` relay range) issuing RFC-compliant short-lived HMAC-SHA1 TURN REST credentials.

### 1.4 iOS PushKit & WebRTC Audio Session Iron Laws
1. **PushKit Single-Push & Synchronous Report Law**:
   - Send PushKit (`apns-push-type: voip`, `apns-expiration: 0`, `apns-priority: 10`) **ONLY ONCE** on initial `call.inbound_ringing`.
   - Inside `pushRegistry(_:didReceiveIncomingPushWith:for:completion:)`, iOS **MUST** unconditionally report the call to `CallKit` (`CXProvider`) or `LiveCommunicationKit` (`ConversationManager`, iOS 17.4+ for China `CH/A` iPhones) on the immediate turn before invoking `completion()`.
   - **NEVER** send a second VoIP PushKit push to cancel a ringing call. Early caller hangup MUST be delivered over WebSocket via `call.hangup(REMOTE_CANCEL)` (or snapshot sync upon WS connect).
2. **WebRTC `RTCAudioSession` Manual Lifecycle Lock**:
   - At app startup: `useManualAudio = true` and `isAudioEnabled = false` (`playAndRecord`, `[.allowBluetooth, .allowBluetoothA2DP]`, `.voiceChat`).
   - Activate **ONLY** inside `didActivate(audioSession:)` (`audioSessionDidActivate(audioSession)` + `isAudioEnabled = true`).
   - Deactivate **IMMEDIATELY** inside `didDeactivate(audioSession:)` (`isAudioEnabled = false` + `audioSessionDidDeactivate(audioSession)`).
3. **End-to-End Zero-Knowledge Push Privacy (Direct APNs & App Store Push Relay)**:
   - Server encrypts VoIP (`encrypted_voip`), SMS (`encrypted_sms`), and system alert (`encrypted_alert`) payloads with pre-shared **AES-256-GCM** (`nonce[12] || ciphertext || tag[16]`), supporting both direct `.p8` APNs and the stateless App Store Blind Push Relay (`cellbridge-server push-relay`). `VoIPPushManager` decrypts `encrypted_voip` synchronously in memory (`<0.1ms`) before reporting to CallKit/LiveCommunicationKit; `NotificationServiceExt` decrypts SMS/alerts locally via App Group Keychain, persists to shared SQLite WAL store, and extracts 4–8 digit OTP codes.

---

## 2. Monorepo Directory Structure

```text
.
├── README.md                       # English overview, compatibility matrix & quick start
├── README.zh-CN.md                 # Simplified Chinese overview & quick start
├── LICENSE                         # MIT License
├── CONTRIBUTING.md                 # Contribution workflow, testing & device report guide
├── SECURITY.md                     # Cryptographic threat model & vulnerability disclosure policy
├── CHANGELOG.md                    # Release history & architectural milestones
├── AGENTS.md                       # Hardware redlines, protocol rules & build commands
├── CLAUDE.md                       # Mirror pointer for Claude Code compatibility
├── Makefile                        # Unified build, codegen, test & packaging targets
├── docs/
│   ├── architecture.md             # System topology, E2EE push, ICE-TCP mux, federation & Call Shield
│   ├── deployment.md               # Docker/systemd deployment, dual-CA, CN↔Global cluster & CLI reference
│   └── outbound-audio.md           # Digital call audio pipeline, ringback isolation & troubleshooting
├── proto/
│   └── cellbridge/v1/bridge.proto  # Canonical Protobuf v3 schema across Go, Android & iOS
├── server/                         # Go 1.24+ single-binary signaling, WebRTC B2BUA, TURN & APNs gateway
│   ├── cmd/cellbridge-server/
│   ├── deploy/                     # One-command installer (install.sh) & hardened systemd unit
│   ├── internal/
│   │   ├── pb/                     # Generated Protobuf bindings + dual Proto/JSON wire codec
│   │   ├── signaling/              # WebSocket hub, mTLS/JWT auth, CN↔Global federation, Call Shield
│   │   ├── media/                  # pion/webrtc/v4 zero-copy RTP, single-port ICE-TCP mux & pion/turn/v4
│   │   ├── push/                   # HTTP/2 .p8 PushKit VoIP + APNs Time-Sensitive + stateless push-relay
│   │   └── store/                  # Pure-Go SQLite (WAL) durable SMS, call logs, devices & catch-up sync
│   └── Dockerfile
├── android/                        # Kotlin, MinSDK 33 (Android 13+ Universal Multi-Brand Gateway)
│   ├── app/src/main/java/com/cellbridge/agent/
│   │   ├── config/                 # Direct-Boot GatewayConfig & android-provision.json parser
│   │   ├── telecom/                # Companion + Headless ROLE_DIALER InCallService & Dual-SIM/eSIM control
│   │   ├── audio/                  # 3-tier digital audio + TelecomRingbackRoute + RX recovery
│   │   ├── shield/                 # System CallScreeningService + OEM spam mark sync bridge
│   │   ├── sms/                    # Priority-max SMS/WAP/Flash receiver + ContentObserver + Sender
│   │   ├── rtc/                    # WebRTC PeerConnection + AEC/NS-off ADM + low-pass downsampler
│   │   ├── hardware/               # DeviceProfile + Multi-OEM ChargeControlCatalog + 180s watchdog
│   │   ├── signaling/              # TLS 1.3 WebSocket client with dual-node failover & offline replay
│   │   ├── debug/                  # Phase 0 ADB broadcast dialer, provisioner & WAV tone probe
│   │   └── service/                # Persistent BridgeForegroundService
│   └── magisk-module/              # Universal Magisk / KernelSU / APatch priv-app packaging scripts
└── ios/                            # Swift 6 + SwiftUI, iOS 17.4+
    ├── CellBridge.xcodeproj
    ├── CoreTests/                  # Swift Package Manager unit test suite (swift test)
    ├── CellBridgeApp/
    │   ├── CallEngine/             # CallUIAdapter: CallKit & LiveCommunicationKit (CH/A safe + Hold)
    │   ├── Push/                   # PushKit VoIP & APNs category/action handlers
    │   ├── RTC/                    # WebRTC.xcframework + RTCAudioSession manual audio lock + ICE restart
    │   ├── Signaling/              # NWConnection TLS 1.3 WebSocket (Dual-CA + Node Pinning/Auto Probe)
    │   ├── Shared/                 # Keychain, Pairing, AES-256-GCM, OTP, Contacts, SQLite WAL store
    │   └── UI/                     # Dual-SIM dialer, SMS chat, Call Shield & unified Gateway tab
    └── NotificationServiceExt/     # Decrypts APNs SMS, persists to SQLite & extracts lock-screen OTP
```

---

## 3. Build, Test & Verification Commands

### Protobuf Code Generation
```bash
make proto
```

### Go Server & App Store Push Relay (`server/`)
```bash
cd server && go test -v -race ./...
cd server && go build -o bin/cellbridge-server ./cmd/cellbridge-server
# Zero-config self-hosted boot (auto-generates Root CA, TLS cert, Ed25519 & AES-256-GCM keys in ./data):
./server/bin/cellbridge-server --data-dir ./data --public-ip 127.0.0.1
# Issue a fresh 30-minute OTA pairing code (mints per-device Android P-256 mTLS cert & iOS Ed25519 JWT via /api/v1/enroll):
./server/bin/cellbridge-server enroll --data-dir ./data --host 127.0.0.1
# Audit or revoke individual paired Android / iOS devices without re-keying other devices:
./server/bin/cellbridge-server devices list --data-dir ./data
./server/bin/cellbridge-server devices revoke <device_id> --data-dir ./data
# Export / join an active-active CN <-> Global federated relay cluster:
./server/bin/cellbridge-server cluster export --data-dir ./data --origin-host cn.example.com:8443 --out cluster-bundle.json
./server/bin/cellbridge-server cluster join --bundle cluster-bundle.json --data-dir ./data-peer --node-id global --public-ip 127.0.0.1
# Run the stateless Zero-Knowledge App Store Push Relay (`POST /v1/push`):
./server/bin/cellbridge-server push-relay --listen :8444 --apns-p8 AuthKey.p8 --apns-key-id KEYID --apns-team-id TEAMID
```

### Android Gateway & GitHub Release Artifacts (`android/`)
```bash
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
cd android && ./gradlew assembleDebug assembleRelease testDebugUnitTest
cd android && ./magisk-module/build-module.sh
```

### Phase 0 ADB Verification on Any Rooted Android 13+ Gateway
```bash
# 1. Dial carrier hotline (10086 / 10010) on SIM slot 0:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. Activate digital call tap: record downlink to WAV & inject test tone uplink:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```

### iOS Client & Notification Extension (`ios/`)
```bash
cd ios/CoreTests && swift test
xcodebuild -project ios/CellBridge.xcodeproj \
  -scheme CellBridgeApp \
  -destination 'generic/platform=iOS Simulator' \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO build
```
