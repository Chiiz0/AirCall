<div align="center">

# AirCall

**Self-Hosted Dual-SIM & eSIM Cellular Voice, OTP SMS, and Anti-Spam Bridge for Android 13+ & iPhone**

[![CI](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml/badge.svg)](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml)
[![Release](https://github.com/Chiiz0/AirCall/actions/workflows/release.yml/badge.svg)](https://github.com/Chiiz0/AirCall/releases)
[![Go 1.24+](https://img.shields.io/badge/Go-1.24+-00ADD8?logo=go&logoColor=white)](server/)
[![Android 13+](https://img.shields.io/badge/Android-13%2B%20(Root)-3DDC84?logo=android&logoColor=white)](android/)
[![iOS 17.4+](https://img.shields.io/badge/iOS-17.4%2B%20(Swift%206)-000000?logo=apple&logoColor=white)](ios/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**English** | [简体中文](README.zh-CN.md)

</div>

---

**AirCall** (built on the `CellBridge` protocol stack) turns any rooted **Android 13+ (API 33+)** smartphone into an unattended, pure-digital Dual-SIM / eSIM cellular voice and SMS gateway for your **iPhone (`iOS 17.4+`, supporting both Global `CallKit` and China `CH/A` `LiveCommunicationKit`)** — powered by a single-binary self-hosted Go WebRTC relay with end-to-end encrypted zero-knowledge push notifications.

No legacy SIP/Asterisk/FreeSWITCH servers, no fragile SoC-specific `tinymix` mixer hacks, no `$99/yr` Apple Developer account required for self-hosters, and zero plaintext exposure to third-party relays.

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [Key Features](#key-features)
- [Android Hardware & ROM Compatibility](#android-hardware--rom-compatibility)
- [Quick Start (3-Minute Self-Hosting)](#quick-start-3-minute-self-hosting)
- [Dual-Node CN ↔ Global Federation](#dual-node-cn--global-federation)
- [Building & Testing from Source](#building--testing-from-source)
- [Documentation](#documentation)
- [Security & Privacy](#security--privacy)
- [Contributing](#contributing)
- [License](#license)

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph Android["Rooted Android 13+ Gateway\n(APK + Universal Magisk/KSU/APatch)"]
        A1["3-Tier Digital Call Audio\nMODE_CALL_REDIRECT / TYPE_TELEPHONY / COMPAT"]
        A2["Dual-SIM & eSIM Telecom + OTP SMS"]
        A3["CallScreeningService + Charge Bypass"]
    end

    subgraph Cluster["User's Self-Hosted Relay (Single Node or CN ↔ Global Pair)"]
        S1["Auto-Bootstrap PKI & E2EE Key\n(--auto-init · /api/v1/enroll)"]
        S2["Single-Port TLS 1.3 + ICE-TCP\n(8443/tcp · SQLite WAL · Call Shield)"]
        S3["Pion WebRTC Zero-Copy Opus Relay\n(3479/udp ICEUDPMux + 3478/udp TURN)"]
    end

    subgraph PushPath["Zero-Knowledge Push Path"]
        R1["Stateless Blind Push Relay\n(or Direct .p8 APNs)"]
        P1["Apple PushKit VoIP &\nTime-Sensitive APNs"]
    end

    subgraph iPhone["iPhone Client (iOS 17.4+ · Swift 6)"]
        I1["CallKit (Global) &\nLiveCommunicationKit (CH/A)"]
        I2["NotificationServiceExt\nAES-256-GCM Decrypt & Lock-Screen OTP"]
        I3["Opus 48kHz + Manual RTCAudioSession"]
    end

    Android <-->|"Per-Device P-256 mTLS\n+ SRTP (3479/udp or 8443/tcp)"| Cluster
    Cluster <-->|"Pinned Root CA / Dual-CA + Ed25519 JWT\n+ SRTP (3479/udp or 8443/tcp)"| iPhone
    Cluster -->|"AES-256-GCM Ciphertext Only"| R1
    R1 -->|"HTTP/2 ES256"| P1
    P1 -->|"Sealed Payload"| iPhone
```

---

## Key Features

### 1. Cross-SoC Pure Digital Call Audio (`android/.../audio/`)
- **Zero `tinymix` / `tinyalsa` Fragility**: Built exclusively on Android 13+ privileged audio routing across Qualcomm AudioReach (`SM8550`+), MediaTek Dimensity, Google Tensor, and Samsung Exynos, negotiating `48 / 32 / 16 / 8 kHz` (`PCM_16BIT`, `MONO`, `20 ms` frames) with continuous low-pass anti-aliasing resampling to WebRTC `48 kHz` Opus:
  - **Strategy A (`MODE_CALL_REDIRECT`)**: Uses `AudioManager.MODE_CALL_REDIRECT` + `AudioAttributes.Builder.setForCallRedirection()` to capture downlink and inject uplink digitally while `AudioPolicyService` disconnects the physical earpiece and microphone.
  - **Strategy B (`TYPE_TELEPHONY` Hot-Swap Fallback)**: Automatically detects zero-energy/stalled downlink or vendor rejection and binds directly to `AudioDeviceInfo.TYPE_TELEPHONY` with physical stream & mic mute protection.
  - **Strategy C (`INCALL_REDIRECT_COMPAT`)**: Fallback for heavily customized ROMs where Java `setMode(5)` is blocked while native `AudioPolicyManager` still honors `setForCallRedirection()` under `MODE_IN_CALL`.
- **Silent Physical Ringback Isolation (`TelecomRingbackRoute`)**: Redirects Android UID `1000` Telecom signaling tones into `REMOTE_SUBMIX` so the Android phone stays completely silent during outbound dialing while forwarding carrier early media or clean `450 Hz` digital ringback to iPhone.
- **Full-Duplex WebRTC Pipeline**: Disables Android hardware/software AEC and NS on pure digital streams to preserve natural double-talk clarity without clipping.

### 2. Unattended Multi-OEM Hardware Guardian (`android/magisk-module/` & `hardware/`)
- **Universal Magisk / KernelSU / APatch Priv-App Module**: Mounts into `/system/priv-app/CellBridgeAgent`, dynamically injects vendor SELinux rules only when detected on device, and exempts the daemon from Doze, App Standby, ColorOS `OplusHansManager`, Xiaomi HyperOS/MIUI `Millet`/`PowerKeeper`, Samsung `Freecess`, and vivo `ABE`.
- **Headless or Companion Dialer**: Runs non-intrusively alongside stock OEM dialers (`BridgeInCallService`) or optionally claims `ROLE_DIALER` (`HeadlessInCallService`) for 100% screen-off background calling.
- **Polarity-Aware Battery Charge Bypass (`ChargeControlCatalog`)**: Holds battery between **45% and 55%** with an immediate **42.0 °C** thermal cutoff + remote iOS alert across OnePlus/OPPO/Realme, Google Pixel, Xiaomi, Samsung, vivo, and custom sysfs nodes (`/sys/path:enable:disable`).
- **180s Baseband Watchdog & OTP Anti-Blocking**: Automatically cycles airplane mode after 180 seconds of cellular/IMS VoLTE outage; combines max-priority `SMS_RECEIVED` / `WAP_PUSH_RECEIVED` receivers with a `content://sms` observer deduplicated over `[sender, sha256(body), ±5s]`.

### 3. Single-Binary Go Relay & Active-Active Federation (`server/`)
- **Zero External Dependencies**: Pure Go binary (`CGO_ENABLED=0`) bundling TLS 1.3 WebSocket signaling (Protobuf v3 + canonical JSON), `pion/webrtc/v4` zero-transcode Opus RTP forwarding, embedded `pion/turn/v4`, and pure-Go SQLite (WAL).
- **Single-Port TCP Multiplexing (`8443/tcp`)**: Non-destructively peeks the first 4 bytes on `:8443/tcp` to demultiplex TLS 1.3 HTTPS/WSS (`/ws`, `/ws/peer`, `/api/v1/enroll`, `/healthz`) and **RFC 4571 WebRTC ICE-TCP**, ensuring voice calls connect even on UDP-blocked firewalls alongside primary `:3479/udp` `ICEUDPMux`.
- **Zero-Config PKI & Dual-CA Support**: `--auto-init` mints an ECDSA P-256 Root CA, Apple SC-081v3 compliant 45-day auto-renewing TLS leaf certificates, Ed25519 JWT keys, and a 256-bit `AES-256-GCM` E2EE push key on first boot — while also supporting public Let's Encrypt certificates alongside the internal mTLS CA.
- **Active-Active CN ↔ Global Cluster (`cluster export` / `cluster join`)**: Federates two nodes over a single mTLS WebSocket trunk (`/ws/peer`), syncing devices, SMS, call logs, and spam policies while bridging live Opus RTP across regions and delegating APNs pushes when one node cannot reach Apple directly.

### 4. Universal Call Shield & Cloud Spam Intelligence (`shield/`)
- **Pre-PushKit Silent Interception**: Screens inbound calls via Android's system `CallScreeningService` (`ROLE_CALL_SCREENING`) and server-side policy evaluation, dropping spam calls (`SPAM_INTERCEPTED`) *before* sending a VoIP push to iPhone.
- **Per-SIM Granular Rules & Privacy Hashes**: Independent SIM 1 / SIM 2 toggles for roaming/OTP-only block-all, anonymous callers, strangers (matched via salted 16-hex SHA-256 contact hashes — contacts never leave iPhone in plaintext), marketing (`400/800/1010/95xxxx` while keeping 5-digit `955xx` banks), virtual carriers (`170/171/162/165/167`), international prefixes, 3-minute repeated-call breakthrough, and quiet hours.
- **Self-Hosted Threat Intelligence**: Aggregates OEM spam marks (`OEM_CLOUD_MARK`), periodic remote TXT/JSON blocklist feeds, and optional custom HTTP lookup webhooks (`< 250 ms` budget).

### 5. Native iOS Client (`ios/`, `iOS 17.4+`)
- **iPhone Duo** keeps conversations, call screening and gateway details beside their lists when space permits. The dialer and in-call controls adapt to the fold. Build with the [iOS 27.1 SDK or later](https://developer.apple.com/iphone-duo/prepare/) for full display support.
- **ProMotion** lets the system vary refresh rates during scrolling and transitions. The app keeps the call timer on a one-second schedule.
- **Global & China `CH/A` Call UI**: Unified adapter supporting both `CallKit` (`CXProvider`) and China-compliant `LiveCommunicationKit` (`ConversationManager`), complete with call hold, mute, speaker/Bluetooth routing, and local contact resolution.
- **In-Call 1-Tap OTP Auto-DTMF**: Native Phone-style frosted-glass call overlay detects fresh verification codes received within the last 10 minutes and transmits them as sequential DTMF tones in one tap.
- **Lock-Screen E2EE SMS & OTP Extraction**: `NotificationServiceExt` decrypts `AES-256-GCM` SMS notifications locally in the App Group, persists to SQLite WAL, and extracts 4–8 digit OTP codes for lock-screen copy and per-SIM quick reply.
- **Relay selection** lets you compare latency automatically or connect directly to either regional node.

---

## Android Hardware & ROM Compatibility

Requires **Android 13+ (API 33+)** with **Magisk, KernelSU, or APatch** root access.

| OEM / Firmware | SoC Platforms | Digital Call Audio Strategy | Smart Charge Bypass Node (`enable` / `disable`) |
| :--- | :--- | :--- | :--- |
| **OnePlus / OPPO / Realme** (ColorOS / OxygenOS / RealmeUI) | Snapdragon AudioReach / Dimensity | Strategy A (`MODE_CALL_REDIRECT`) + auto B fallback | `oplus_chg/battery/mmi_charging_enable` (`1` / `0`) |
| **Google Pixel 7 / 8 / 9+** (Pixel UI / GrapheneOS / LineageOS) | Tensor G2–G4 / Snapdragon | Strategy A (`MODE_CALL_REDIRECT`), native pSIM + eSIM | `soc:google,charger/charge_disable` (`0` / `1`) |
| **Xiaomi / Redmi / POCO** (HyperOS / MIUI 14+) | Snapdragon / Dimensity | Strategy A with automatic B / C fallback | `qcom-battery/input_suspend` or `tran_aichg_disable_charger` (`0` / `1`) |
| **Samsung Galaxy S / Z / A** (OneUI 5.1+) | Snapdragon / Exynos | Strategy A → Strategy B (`ICCID` SIM matching) | `power_supply/battery/batt_slate_mode` (`0` / `1`) |
| **vivo / iQOO** (OriginOS / FuntouchOS) | Snapdragon / Dimensity | Strategy A with automatic B / C fallback | `power_supply/cms/charging_enabled` (`1` / `0`) |
| **Honor / Sony / ASUS / Motorola / Nothing / AOSP** | Snapdragon / Dimensity | 3-Tier Adaptive (`A → B → C`) | `input_suspend` (`0` / `1`), `charging_enabled` (`1` / `0`), or custom override |

---

## Quick Start (3-Minute Self-Hosting)

### Required Firewall Ports

| Port | Protocol | Purpose |
| :--- | :--- | :--- |
| `8443` | `TCP` | TLS 1.3 WebSocket signaling (`/ws`, `/ws/peer`), OTA pairing (`/api/v1/enroll`), `/healthz`, and WebRTC **ICE-TCP** fallback |
| `3479` | `UDP` | Single-port `pion/webrtc` `ICEUDPMux` zero-transcode Opus media relay |
| `3478` & `49152-49252` | `UDP` | Embedded `pion/turn` server with short-lived HMAC-SHA1 credentials for CGNAT / symmetric 5G NAT |

### 1. Start the Self-Hosted Relay Server

**Option A — Docker Compose (Recommended)**

```bash
git clone https://github.com/Chiiz0/AirCall.git
cd AirCall

CELLBRIDGE_PUBLIC_IP=<YOUR_SERVER_PUBLIC_IPV4> \
CELLBRIDGE_PUSH_RELAY_URL=https://push.cellbridge.app \
docker compose up -d

# View the auto-generated 24h one-time pairing code, cellbridge://enroll link, and terminal QR code:
docker compose logs cellbridge-server
```

**Option B — One-Command Linux Installer**

```bash
curl -fsSL https://raw.githubusercontent.com/Chiiz0/AirCall/main/server/deploy/install.sh | sudo bash
```

### 2. Pair the Android 13+ Gateway (Zero ADB Required)

1. Download `CellBridge-Magisk-<version>.zip` from [GitHub Releases](https://github.com/Chiiz0/AirCall/releases), flash it in **Magisk / KernelSU / APatch**, and reboot.
2. Open **AirCall** on the Android phone, enter your server URL (`https://<YOUR_SERVER_IP>:8443`) and pairing code (`CB-XXXX-XXXX-XXXX-XXXX`) under **Quick Pair with Self-Hosted Server**, and tap **One-Tap Pair**.
3. The server dynamically mints a dedicated **per-device ECDSA P-256 mTLS client certificate** stored in Direct-Boot storage so the gateway reconnects automatically even after unattended reboots before lock-screen unlock.

### 3. Pair the iPhone Client (`iOS 17.4+`)

1. Open **AirCall** on your iPhone (`iOS 17.4+`) and go to the **Gateway (`网关`)** tab.
2. Scan the terminal QR code, tap the `cellbridge://enroll?...` link, or enter the server address + `CB-XXXX-XXXX-XXXX-XXXX` pairing code.
3. AirCall verifies the Root CA SHA-256 fingerprint (`ca_fp`) and stores the pinned CA, per-device Ed25519 JWT, and 256-bit `AES-256-GCM` E2EE push key inside the App Group Keychain.

### Device Management & Instant Revocation

```bash
# Mint a fresh 30-minute one-time pairing code & terminal UTF-8 QR code:
docker exec cellbridge-server cellbridge-server enroll --data-dir /data --host <YOUR_SERVER_PUBLIC_IPV4>

# Audit all paired Android & iOS devices, auth modes, last IPs, and timestamps:
docker exec cellbridge-server cellbridge-server devices list --data-dir /data

# Immediately revoke a lost or retired device (blacklists credential, purges push tokens, drops live sessions):
docker exec cellbridge-server cellbridge-server devices revoke <device_id> --data-dir /data
```

---

## Dual-Node CN ↔ Global Federation

For cross-border travelers (e.g., an Android gateway stationed in mainland China paired with an iPhone roaming globally), AirCall supports active-active federation between two self-hosted servers without external databases or message brokers:

```bash
# 1. Export the shared PKI and E2EE trust bundle from the CN node.
cellbridge-server cluster export --data-dir ./data --origin-host cn.example.com:8443 --out cluster-bundle.json

# 2. Securely copy cluster-bundle.json to the Global node and initialize it.
cellbridge-server cluster join --bundle cluster-bundle.json --data-dir ./data --node-id global \
  --public-ip <GLOBAL_IPV4> --public-host global.example.com

# 3. Start the Global node and connect it to its CN peer over mTLS.
cellbridge-server --data-dir ./data --node-id global --node-region global \
  --public-ip <GLOBAL_IPV4> --public-host global.example.com \
  --peer-url wss://cn.example.com:8443/ws/peer
```

Both nodes are peers. After they connect, `cellbridge-server enroll` includes both addresses (`alt=...`) in the pairing QR code. On iPhone, open **网关 → 中继节点 → 连接方式** and choose **自动优选** (automatic), **国内节点** (CN), or **国际节点** (Global). If you pick a node, the app connects directly to it at startup and on reconnect, skipping latency probes. Self-hosted nodes with no known region appear by address. See the [deployment guide](docs/deployment.md).

---

## Building & Testing from Source

### Prerequisites
- **Go** `1.24+` & `protoc` (for `proto/` codegen)
- **JDK 17** & **Android SDK** (`API 33+`)
- **Xcode 16+** & **Swift 6** (macOS, for building `ios/`)

### Common `Makefile` Targets

```bash
# Run the full test suite (Go -race unit/e2e + Android JUnit + iOS Swift 6 CoreTests):
make test

# Regenerate Go & Android Protobuf bindings from proto/cellbridge/v1/bridge.proto:
make proto

# Build static Go relay binary, signed Android Release APK + Magisk ZIP, and iOS app:
make server release-android ios
```

### Phase 0 Hardware Audio Verification (ADB)

To independently verify digital downlink capture and uplink injection on a new Android 13+ ROM before pairing:

```bash
# 1. Place a test call (e.g. carrier hotline 10086 / 10000) on SIM slot 0:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. Record 15s of pure digital downlink WAV while injecting an uplink test tone:
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```

---

## Documentation

| Document | Description |
| :--- | :--- |
| [README.zh-CN.md](README.zh-CN.md) | Full project overview and quick-start guide in Simplified Chinese (简体中文完整文档) |
| [docs/architecture.md](docs/architecture.md) | System topology, zero-knowledge E2EE push model, single-port ICE-TCP mux, dual-node federation, and Call Shield internals |
| [docs/deployment.md](docs/deployment.md) | Production deployment guide (Docker, `systemd`, Let's Encrypt dual-CA, CN ↔ Global cluster setup, CLI & env var reference) |
| [docs/outbound-audio.md](docs/outbound-audio.md) | End-to-end call audio pipeline, `TelecomRingbackRoute` isolation, OEM fallback heuristics, and no-audio troubleshooting |
| [AGENTS.md](AGENTS.md) | Non-negotiable hardware redlines, PushKit & `RTCAudioSession` invariants, and coding agent architecture constraints |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Development workflow, testing standards, device compatibility reports, and pull request guidelines |
| [SECURITY.md](SECURITY.md) | Cryptographic threat model, credential isolation, and vulnerability disclosure policy |
| [CHANGELOG.md](CHANGELOG.md) | Release history and notable architectural changes |

---

## Security & Privacy

- **100% Self-Hosted Voice & SMS Storage**: Voice RTP media and SQLite WAL message/call stores live exclusively on your own server and paired devices.
- **End-to-End Encrypted Push (`AES-256-GCM`)**: Incoming call wakeups (`encrypted_voip`), SMS messages (`encrypted_sms`), and thermal alerts (`encrypted_alert`) are sealed with your server's private 256-bit key (`nonce[12] || ciphertext || tag[16]`). Neither the stateless blind push relay nor Apple APNs can see caller numbers, SMS text, or OTP codes.
- **Per-Device Credentials & Instant Revocation**: Each paired Android gateway receives a unique ECDSA P-256 mTLS client certificate and each iPhone receives a unique Ed25519-signed JWT, allowing single-device revocation without re-keying other devices.
- **Zero Plaintext Contact Upload**: Stranger call screening uses salted 16-hex SHA-256 digests (`SHA-256("cb-contact:" + normalizedNumber)`); address book names are resolved strictly locally on iPhone.
- **Public IP lookup** runs when you open Gateway on a paired iPhone outside a call. A separate HTTPS request to `https://ezip.net.cn/api/ip` retrieves the phone’s public IP and region. You can refresh the result manually. The app uses it only to suggest a node. A failed lookup does not block connections. The request contains no pairing data, and the app does not save the IP.

See [SECURITY.md](SECURITY.md) for the complete threat model and responsible disclosure process.

---

## Contributing

Contributions, new Android OEM charge-bypass / audio compatibility reports, and bug fixes are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) and review the hardware/protocol invariants in [AGENTS.md](AGENTS.md) before opening a pull request.

---

## License

Released under the [MIT License](LICENSE).
