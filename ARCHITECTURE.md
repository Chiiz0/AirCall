# CellBridge (AirCall) — Commercial & Self-Hosted Ecosystem Architecture

CellBridge adopts the battle-tested **Self-Hosted Core + Official App Store Client + Zero-Knowledge Blind Push Relay** architecture pioneered by top-tier open-source / commercial ecosystems (Tailscale, Home Assistant, Bark, Vaultwarden, Signal).

End users enjoy **100% private self-hosted signaling, voice media, and SMS storage** on their own server, install the **Android Gateway edition directly from GitHub Releases**, and install the **standard iOS client directly from the Apple App Store** — **without** needing an Apple Developer `$99/yr` `.p8` certificate, Xcode compilation, or USB/ADB provisioning.

---

## 1. End-to-End Production Topology

```mermaid
flowchart LR
    subgraph Android["Rooted Android 13+ Gateway\n(GitHub Releases APK + Magisk ZIP)"]
        A1["3-Tier Digital Call Audio\nMODE_CALL_REDIRECT / TYPE_TELEPHONY / COMPAT"]
        A2["Dual-SIM & eSIM Telecom + OTP SMS"]
        A3["Multi-OEM Charge Lock & 180s Watchdog"]
    end

    subgraph UserVPS["User's Self-Hosted Server\n(1-Command Docker / install.sh)"]
        S1["Auto-Bootstrap PKI & E2EE Key\n(--auto-init + /api/v1/enroll)"]
        S2["TLS 1.3 Signaling Hub\n(8443/tcp · SQLite WAL)"]
        S3["Pion WebRTC Zero-Copy Relay\n(3479/udp ICEUDPMux + 3478/udp TURN)"]
    end

    subgraph OfficialRelay["Official Stateless Push Relay\n(cellbridge-server push-relay)"]
        R1["Zero-Knowledge Blind Proxy\n(Holds App Store .p8 Key · Zero DB)"]
    end

    subgraph APNs["Apple Push Notification service"]
        P1["HTTP/2 PushKit VoIP & Time-Sensitive APNs"]
    end

    subgraph iPhone["Official Apple App Store iOS Client\n(com.cellbridge.ios · iOS 17.4+)"]
        I1["VoIPPushManager (<0.1ms AES-GCM Open)\nCallKit (Global) / LiveCommunicationKit (CH/A)"]
        I2["NotificationServiceExt\nLock-Screen OTP Extraction & SQLite WAL"]
        I3["WebRTC Opus 48kHz + Manual RTCAudioSession"]
    end

    Android <-->|"TLS 1.3 mTLS (Per-Device P-256)\n+ UDP 3479 SRTP"| UserVPS
    UserVPS <-->|"TLS 1.3 Pinned Root CA + Ed25519 JWT\n+ UDP 3479 SRTP"| iPhone
    UserVPS -->|"AES-256-GCM Ciphertext Only\n(encrypted_voip / encrypted_sms)"| OfficialRelay
    OfficialRelay -->|"ES256 .p8 Signed HTTP/2"| APNs
    APNs -->|"Wake Sealed Ciphertext"| iPhone
```

See [Outbound call audio and OnePlus 11 verification](OUTBOUND_AUDIO.md) for the ringback route, cellular audio capture, RTP diagnostics and call teardown.

---

## 2. Three-Pillar Distribution & Trust Model

### Pillar 1 — Zero-Friction Self-Hosted Server (`server/`)
1. **First-Boot Auto-Bootstrap (`--auto-init`, enabled by default)**:
   - On first launch against an empty `/data` volume (`docker compose up -d` or `curl -fsSL .../install-server.sh | sudo bash`), `cellbridge-server` automatically generates:
     - Private **ECDSA P-256 Root CA** (`ca.crt` + `ca.key`) and TLS 1.3 Server Certificate (`server.crt` + `server.key`, auto-detecting public IP & SANs).
     - **Ed25519** signing keypair (`ios-ed25519.key`) for iOS client JWT authentication.
     - **256-bit `AES-256-GCM` E2EE Push Key** (`sms-aes256.key`) shared strictly between the user's server and their paired iPhone(s).
   - Emits a ready-to-use **One-Time Pairing Banner** (`CB-XXXX-XXXX-XXXX-XXXX` + `cellbridge://enroll?...` URI with Root CA SHA-256 fingerprint `ca_fp`) directly in container/systemd logs.
2. **Dynamic OTA PKI Enrollment (`POST /api/v1/enroll` & `cellbridge-server enroll`)**:
   - Each pairing code (`enrollment_tokens` table in SQLite) can be redeemed **at most once per role** (`android` and `ios`) before expiration, guarded by per-IP brute-force rate limiting.
   - **Android Redemption**: Dynamically mints a **dedicated per-device ECDSA P-256 client certificate** (`CN=android-<device_id>`) signed by the server's Root CA (`MintAndroidClientCert`). Compromising or retiring one Android gateway never requires re-keying other devices.
   - **iOS Redemption**: Dynamically signs a **dedicated per-device Ed25519 JWT** (`sub=<device_id>`) and delivers the server's Root CA PEM + 32-byte `AES-256-GCM` key over `ca_fp`-verified TLS 1.3 (`SecTrust`).

### Pillar 2 — GitHub Releases Universal Android 13+ Edition (`android/`)
1. **Dual Release Artifacts (`.github/workflows/release.yml`)**:
   - `CellBridgeAgent-<tag>.apk`: Signed Release APK (`R8` shrunk, `priv-app` compatible).
   - `CellBridge-Magisk-<tag>.zip`: Universal Magisk / KernelSU / APatch module mounting `/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk`, granting `CALL_AUDIO_INTERCEPTION` / `MODIFY_AUDIO_ROUTING` / `CAPTURE_AUDIO_OUTPUT`, dynamically injecting vendor SELinux rules only when present, and exempting the daemon from ColorOS/HyperOS/OneUI/OriginOS background killers.
2. **Zero-PC / Zero-ADB OTA Pairing**:
   - Users open `CellBridge` on the Android phone, enter `Server IP/Domain + Pairing Code` (or tap a `cellbridge://enroll?...` link), and the app automatically fetches its dedicated mTLS client certificate into Direct-Boot storage (`createDeviceProtectedStorageContext`) so the gateway reconnects immediately after unattended reboots before lock-screen unlock.

### Pillar 3 — Official Apple App Store iOS Client & Zero-Knowledge Push Relay (`ios/` + `push-relay`)
1. **Why a Zero-Knowledge Push Relay Is Essential for App Store Distribution**:
   - Apple requires every APNs / PushKit request waking an App Store binary (`com.cellbridge.ios`) to be signed by the App Store publisher's private `.p8` key.
   - Shipping that `.p8` key inside open-source self-hosted binaries is impossible, while forcing end users to pay `$99/year` and compile Xcode themselves destroys usability.
2. **Zero-Knowledge Cryptographic Guarantee (`server/internal/push/relay.go`)**:
   - The user's self-hosted `cellbridge-server` seals **all** push payloads locally with the user's private `AES-256-GCM` key (`nonce[12] || ciphertext || tag[16]`):
     - Incoming call wakeups → `encrypted_voip` (hiding caller number, caller name, SIM label, and SDP offer).
     - Inbound OTP / SMS → `encrypted_sms` (hiding sender, OTP digits, and message text).
     - Hardware / thermal alerts → `encrypted_alert`.
   - The self-hosted server sends `{push_type, device_token, dedup_id, encrypted_payload}` to `cellbridge-server push-relay` (e.g. `https://push.cellbridge.app`).
   - `push-relay` is **100% stateless (zero database)**, never possesses the user's `AES-256-GCM` key, enforces per-IP & per-token rate limits, enforces PushKit single-push deduplication (`dedup_id` = `SHA-256(call_id)`), and forwards the opaque ciphertext over HTTP/2 to Apple APNs.
   - Advanced users who compile their own Xcode bundle ID can still pass `--apns-p8` directly to bypass the relay at any time.
3. **Synchronous PushKit Compliance & App Store Guidelines (`ios/`)**:
   - Inside `VoIPPushManager.pushRegistry(_:didReceiveIncomingPushWith:for:completion:)`, `CryptoKit.AES.GCM.open` decrypts `encrypted_voip` synchronously in memory (`< 0.1 ms` — zero network I/O) and immediately reports the call to `CallKit` (Global) or `LiveCommunicationKit` (China `CH/A`, `iOS 17.4+`) before `completion()` returns.
   - Ships complete **Apple Privacy Manifests (`PrivacyInfo.xcprivacy`)** on both `CellBridgeApp` and `NotificationServiceExt`, **1-Tap Local Data & Keychain Wipe** in Settings, and an offline **App Store Review Demo Mode** so Apple App Review examiners can verify the full dialer, SMS OTP UI, and gateway telemetry without owning rooted Android hardware.

---

## 3. Port & Protocol Matrix

| Port / Protocol | Direction | Component | Purpose |
| :--- | :--- | :--- | :--- |
| `8443/tcp` (TLS 1.3) | Inbound to User VPS | `cellbridge-server` | `/ws` WebSocket control plane (mTLS + Ed25519 JWT), `/api/v1/enroll` OTA pairing, `/healthz` |
| `3479/udp` (ICE/DTLS/SRTP) | Inbound to User VPS | `pion/webrtc/v4` `ICEUDPMux` | Zero-transcode `48kHz` Opus RTP relay across all active calls on a single UDP port |
| `3478/udp` + `49152-49252/udp` | Inbound to User VPS | `pion/turn/v4` | Embedded TURN server with short-lived HMAC-SHA1 credentials for CGNAT / 5G symmetric NAT |
| `443/tcp` (HTTPS / HTTP/2) | Outbound from User VPS | `push-relay` / Apple APNs | Outbound E2EE push dispatch (`POST /v1/push` or direct `api.push.apple.com`) |
