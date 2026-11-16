# CellBridge (AirCall) — Engineering Constraints & Agent Architecture Guide

> **Target Hardware Baseline**: OnePlus 11 China SKU (`PHB110`), Qualcomm Snapdragon 8 Gen 2 (`SM8550` / `kalama`), ColorOS (Android 13+, MinSDK 33) ↔ Self-Hosted Go Relay (`cellbridge-server`) ↔ iPhone (`iOS 17.4+`, China `CH/A` & Global SKUs).

All coding agents (Claude Code, Codex, Cursor, Antigravity) modifying this repository **MUST** obey the hardware facts and protocol invariants documented below before writing or refactoring any code.

---

## 1. Non-Negotiable Hardware & OS Redlines

### 1.1 Qualcomm `SM8550` (`kalama`) Digital Call Audio — NEVER Use `tinymix`
- **FORBIDDEN**: Legacy Qualcomm `tinyalsa` mixer commands (`tinymix`, `Incall_Music Audio Mixer MultiMedia1`, `Voc_Rec_DL`, ALSA PCM card scraping). OnePlus 11 (`SM8550`) uses **Qualcomm AudioReach (AGM + PAL)**; legacy `tinyalsa` incall mixer controls **do not exist** on `SM8550`.
- **REQUIRED ARCHITECTURE (`android/app/.../audio/`)**:
  - Unlock hidden framework APIs at process startup (`Application.attachBaseContext`) via `org.lsposed.hiddenapibypass:hiddenapibypass`.
  - **Strategy A (Primary — Android 13+ Call Redirection)**:
    1. Require `android.permission.CALL_AUDIO_INTERCEPTION`, `MODIFY_AUDIO_ROUTING`, `CAPTURE_AUDIO_OUTPUT`, and `CAPTURE_VOICE_COMMUNICATION_OUTPUT` via `/system/priv-app` whitelist.
    2. Invoke `AudioAttributes.Builder.setForCallRedirection()` reflectively on both:
       - **Downlink Capture (`AudioRecord`)**: Capture remote party voice (`VOICE_DOWNLINK` / `VOICE_CALL`, `48000Hz` with `16000Hz` fallback, `PCM_16BIT`, `MONO`, exact `20ms` frames) → feed WebRTC uplink track.
       - **Uplink Injection (`AudioTrack`)**: Inject WebRTC remote audio (`USAGE_VOICE_COMMUNICATION` + `setForCallRedirection()`, `PCM_16BIT`, `MONO`, `20ms` frames) → cellular baseband TX.
    3. Set `audioManager.mode = 5` (`AudioManager.MODE_CALL_REDIRECT`). `AudioPolicyService` automatically disconnects physical earpiece and physical microphone hardware patches on the OnePlus 11 (zero room noise pickup, silent handset).
    4. Always restore `audioManager.mode = AudioManager.MODE_NORMAL` in `finally` upon call termination.
  - **Strategy B (Automatic Fallback — `TYPE_TELEPHONY` Direct Routing)**:
    - If ColorOS firmware rejects `MODE_CALL_REDIRECT` or produces stalled zero-energy reads, enumerate `audioManager.getDevices(GET_DEVICES_OUTPUTS / GET_DEVICES_INPUTS)` for `AudioDeviceInfo.TYPE_TELEPHONY`, bind `audioTrack.setPreferredDevice(telephonyOut)` and `AudioRecord(VOICE_DOWNLINK)`, and mute handset speaker via `audioManager.adjustStreamVolume(STREAM_VOICE_CALL, ADJUST_MUTE, 0)`.
  - **WebRTC Audio Processing**: Disable software & hardware **AEC** (Acoustic Echo Canceler) and **NS** (Noise Suppressor) on Android `JavaAudioDeviceModule` (`setUseHardwareAcousticEchoCanceler(false)`, `setUseHardwareNoiseSuppressor(false)`). Pure digital capture has zero acoustic echo; disabling AEC preserves full-duplex double-talk clarity.

### 1.2 ColorOS (`PHB110`) Anti-Freeze & Hardware Persistence
- **OplusHansManager Freeze Bypass**:
  - Deploy APK as `/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk` via Magisk / KernelSU / APatch module (`android/magisk-module/`).
  - Whitelist in Doze (`dumpsys deviceidle whitelist +com.cellbridge.agent`), grant SMS/Audio `appops`, and run `BridgeForegroundService` continuously from `service.sh` and `BOOT_COMPLETED`.
- **Oplus Battery Charge Bypass (`HardwareGuardian`)**:
  - Primary sysfs node: `/sys/class/oplus_chg/battery/mmi_charging_enable`
  - Fallback sysfs node: `/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable`
  - Hysteresis loop (60s interval):
    - Battery `>= 55%` → write `0` (suspend charging, hold ~50%).
    - Battery `<= 45%` and temp `< 40°C` → write `1` (resume charging).
    - Battery temp `>= 42.0°C` → immediately write `0` and dispatch high-temperature APNs Time-Sensitive alert to iPhone.
- **Baseband Self-Healing Watchdog**:
  - Monitor `TelephonyCallback.ServiceStateListener` & IMS registration. If `STATE_OUT_OF_SERVICE` or VoLTE/IMS unregistered persists continuously for `>= 180s`, execute root recovery:
    `cmd connectivity airplane-mode enable && sleep 5 && cmd connectivity airplane-mode disable`
- **ColorOS OTP SMS Anti-Blocking**:
  - Combine max-priority (`2147483647`) `SMS_RECEIVED` + `WAP_PUSH_RECEIVED` / Class-0 receivers with a `content://sms` `ContentObserver` deduplicated over `[normalized_sender, sha256(body), 5s_timestamp_window]`.

### 1.3 Pure Go + WebRTC Stack (Zero SIP / Asterisk / coturn)
- **Control Plane**: Single TLS 1.3 WebSocket (`/ws`) supporting binary Protobuf (`proto/cellbridge/v1/bridge.proto`) and canonical typed JSON Envelope (`seq`, `ack`, `msg_id`, `type`) with mTLS/device-key auth for Android and Ed25519-signed JWT auth for iOS.
- **Media Plane**: `pion/webrtc/v4` zero-transcode RTP Track relay (`TrackRemote` → `TrackLocalStaticRTP`, `audio/opus` `48000/2`, `minptime=10;useinbandfec=1;usedtx=1`, 20ms frames) + embedded `pion/turn/v4` on UDP `3478` issuing RFC-compliant short-lived HMAC-SHA1 TURN REST credentials.

### 1.4 iOS PushKit & WebRTC Audio Session Iron Laws
1. **PushKit Single-Push & Synchronous Report Law**:
   - Send PushKit (`apns-push-type: voip`, `apns-expiration: 0`, `apns-priority: 10`) **ONLY ONCE** on initial `call.inbound_ringing`.
   - Inside `pushRegistry(_:didReceiveIncomingPushWith:for:completion:)`, iOS **MUST** unconditionally report the call to `CallKit` (`CXProvider`) or `LiveCommunicationKit` (`ConversationManager`, iOS 17.4+ for China `CH/A` iPhones) on the immediate turn before invoking `completion()`.
   - **NEVER** send a second VoIP PushKit push to cancel a ringing call. Early caller hangup MUST be delivered over WebSocket via `call.hangup(REMOTE_CANCEL)` (or snapshot sync upon WS connect).
2. **WebRTC `RTCAudioSession` Manual Lifecycle Lock**:
   - At app startup: `useManualAudio = true` and `isAudioEnabled = false` (`playAndRecord`, `[.allowBluetooth, .allowBluetoothA2DP]`, `.voiceChat`).
   - Activate **ONLY** inside `didActivate(audioSession:)` (`audioSessionDidActivate(audioSession)` + `isAudioEnabled = true`).
   - Deactivate **IMMEDIATELY** inside `didDeactivate(audioSession:)` (`isAudioEnabled = false` + `audioSessionDidDeactivate(audioSession)`).
3. **End-to-End SMS Push Privacy**:
   - Server encrypts APNs SMS payloads with pre-shared **AES-256-GCM** (`nonce[12] || ciphertext || tag[16]`). `NotificationServiceExt` decrypts locally on-device via App Group Keychain, persists to shared SQLite WAL store, extracts 4–8 digit OTP codes, and exposes one-tap lock-screen Copy & Quick Reply actions.

---

## 2. Monorepo Directory Structure

```text
.
├── AGENTS.md                       # Hardware redlines, protocol rules & build commands
├── CLAUDE.md                       # Mirror pointer for Claude Code compatibility
├── Makefile                        # Unified build, codegen, test & packaging targets
├── proto/
│   └── cellbridge/v1/bridge.proto  # Canonical Protobuf v3 schema across Go, Android & iOS
├── server/                         # Go 1.24+ single-binary signaling, WebRTC B2BUA, TURN & APNs gateway
│   ├── cmd/cellbridge-server/
│   ├── internal/
│   │   ├── pb/                     # Generated Protobuf bindings + dual Proto/JSON wire codec
│   │   ├── signaling/              # WebSocket hub, mTLS/Ed25519 JWT auth, call state machine
│   │   ├── media/                  # pion/webrtc/v4 zero-copy RTP relay + embedded pion/turn/v4
│   │   ├── push/                   # HTTP/2 .p8 PushKit VoIP + APNs Time-Sensitive + AES-256-GCM
│   │   └── store/                  # Pure-Go SQLite (WAL) durable SMS, call logs & catch-up sync
│   └── Dockerfile
├── android/                        # Kotlin, MinSDK 33 (Android 13+), OnePlus 11 (PHB110)
│   ├── app/src/main/java/com/cellbridge/agent/
│   │   ├── telecom/                # Non-UI Companion InCallService + Dual-SIM placeCall/DTMF
│   │   ├── audio/                  # SM8550 Strategy A (MODE_CALL_REDIRECT) & B (TYPE_TELEPHONY)
│   │   ├── sms/                    # Priority-max SMS/WAP/Flash receiver + ContentObserver + Sender
│   │   ├── rtc/                    # WebRTC PeerConnection + AEC/NS-off JavaAudioDeviceModule
│   │   ├── hardware/               # Oplus mmi_charging_enable daemon + 180s baseband watchdog
│   │   ├── signaling/              # TLS 1.3 WebSocket client with backoff & offline replay
│   │   ├── debug/                  # Phase 0 ADB broadcast dialer & WAV capture/tone probe
│   │   └── service/                # Persistent BridgeForegroundService
│   └── magisk-module/              # Magisk / KernelSU / APatch priv-app packaging scripts
└── ios/                            # Swift 6 + SwiftUI, iOS 17.4+
    ├── CellBridge.xcodeproj
    ├── CellBridgeApp/
    │   ├── CallEngine/             # CallUIAdapter: CallKit & LiveCommunicationKit (CH/A safe)
    │   ├── Push/                   # PushKit VoIP & APNs category/action handlers
    │   ├── RTC/                    # WebRTC.xcframework + RTCAudioSession manual audio lock + ICE restart
    │   ├── Signaling/              # URLSessionWebSocketTask + NWPathMonitor + SyncPull
    │   ├── Shared/                 # App Group Keychain, AES-256-GCM, OTP Regex, SQLite WAL store
    │   └── UI/                     # Dual-SIM dialer, iMessage SMS chat, OnePlus 11 monitor
    └── NotificationServiceExt/     # Decrypts APNs SMS, persists to SQLite & extracts lock-screen OTP
```

---

## 3. Build, Test & Verification Commands

### Protobuf Code Generation
```bash
make proto
```

### Go Server (`server/`)
```bash
cd server && go test -v -race ./...
cd server && go build -o bin/cellbridge-server ./cmd/cellbridge-server
# Generate mTLS certs, Ed25519 JWT keys & AES-256-GCM secret:
./server/bin/cellbridge-server keygen --out ./certs
```

### Android Gateway & Magisk Module (`android/`)
```bash
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
cd android && ./gradlew assembleDebug testDebugUnitTest
cd android && ./magisk-module/build-module.sh
```

### Phase 0 ADB Verification on OnePlus 11 (`PHB110`)
```bash
# 1. Dial carrier hotline (10086 / 10010) on SIM slot 0:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. Activate MODE_CALL_REDIRECT digital tap: record downlink to WAV & inject test tone uplink:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```

### iOS Client & Notification Extension (`ios/`)
```bash
xcodebuild -project ios/CellBridge.xcodeproj \
  -scheme CellBridgeApp \
  -sdk iphonesimulator \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO build
```
