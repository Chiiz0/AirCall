# Changelog

All notable changes to **AirCall** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

### Added
- Android digital-only WebRTC input and playout clocks, cellular TX gating before answer and on hold, and faster PHB110 route recovery.
- Opt-in dedicated gateway mode with a reversible call vibration setting, plus a guarded return to sleep after a ColorOS Telecom wake.
- Phase-specific call quality on iPhone, with gateway write durations, capture gaps, route repairs and silence fill counters.
- Live and historical call quality on iPhone, with per-leg WebRTC statistics, peer RTT and audio queue diagnostics. See the [measurement guide](docs/outbound-audio.md).
- **Unified iOS Gateway Tab**: Combined live Android dual-SIM signal/battery/latency telemetry, audio routing diagnostics, CallKit / LiveCommunicationKit selector, and relay node controls into a single streamlined **Gateway (`网关`)** tab.
- **iOS relay selection** now lists **自动优选**, **国内节点** (CN), and **国际节点** (Global). Both nodes are peers. Choosing one skips latency probes on startup and reconnect. Self-hosted nodes with no known region appear by address.
- **Gateway IP lookup** shows the iPhone’s public IP and region while paired and outside a call. The separate HTTPS lookup at `https://ezip.net.cn/api/ip` supports manual refresh. It never switches nodes or blocks connections. The app sends no pairing information and does not persist the IP.
- **Let's Encrypt Dual-CA & `NWConnection` TLS 1.3 Routing**: Native `NWConnection` WebSocket transport on iOS supporting both public ACME / Let's Encrypt server certificates and pinned private Root CAs simultaneously, plus automatic 45-day Apple SC-081v3 leaf certificate renewal on `cellbridge-server`.
- **Native iOS Phone Keypad & In-Call Auto-DTMF OTP**: Full-screen frosted-glass in-call UI with collapsible status pill, Taptic haptics, smart number formatting, dual-SIM `1`/`2` carrier badges, and 1-tap sequential DTMF transmission for fresh OTP codes received during a call.

### Fixed
- On a locked OnePlus 11, wait for Telecom to remove the call before checking for a disconnect wake. Verify the gateway's own root access and skip sleep after user interaction or a new call.
- iOS can recover earlier when audio stalls and connectivity checks also stop receiving replies. Relay logs distinguish bursts, expired audio and peer disconnects.
- Congested relay and Android queues now discard stale audio first. Federated peers can interleave RTP with large control messages when both support chunking.
- **Physical Ringback Isolation (`TelecomRingbackRoute`)**: Redirected Android UID `1000` Telecom signaling `ToneGenerator` streams into `REMOTE_SUBMIX` so outbound calls no longer ring aloud on the physical Android gateway speaker while streaming carrier early media or `450 Hz` digital ringback to iPhone.
- **Adaptive Downlink Recovery & Anti-Aliasing Uplink Filter**: Excluded `VOICE_CALL` mixed sources from live WebRTC bridging to eliminate self-echo, added proactive pre-answer mute + `TYPE_TELEPHONY` switching heuristics and stuck-RX self-recovery (`TelephonyRxRecovery`), and added a continuous low-pass anti-aliasing filter (`<= 1.5 ms` group delay) when downsampling `48 kHz` WebRTC audio to `32 / 16 / 8 kHz` cellular uplink.
- **Cross-Node Call Ownership & Weak-Network ICE/SDP Recovery**: Scoped offline signal queues to active call IDs, suppressed duplicate outbound dial replays across federated nodes, added exponential SDP offer retry (`4s → 8s → 16s → 32s`), and added automatic mid-call ICE restart when inbound packets stall while `concealedSamples` rises.
- **Immediate Live Device Revocation**: Enforced `cellbridge-server devices revoke` across Android mTLS certificates, per-device tokens, and already-connected live WebSocket/call sessions within ~2 seconds.

---

## [1.1.0] - 2027-01-01

### Added
- **Active-Active CN ↔ Global Dual-Node Federation (`cluster export` / `cluster join`)**: Single-port `:8443` mTLS `/ws/peer` trunk synchronizing paired devices, revocations, SMS, call logs, and spam policies while bridging live Opus RTP frames across regions and delegating APNs pushes automatically.
- **Single-Port TCP Multiplexing (`SplitSinglePortTCP`)**: Non-destructive 4-byte peek on `:8443/tcp` multiplexing TLS 1.3 HTTPS/WSS with RFC 4571 WebRTC ICE-TCP passive host candidates alongside `:3479/udp` `ICEUDPMux`.
- **Universal Call Shield & Cloud Spam Intelligence (`shield/`)**: System-level Android `CallScreeningService` (`ROLE_CALL_SCREENING`) + pre-PushKit server interception (`SPAM_INTERCEPTED`), per-SIM rules, privacy-preserving salted SHA-256 contact hashes, 3-minute repeated-call breakthrough, quiet hours, federated OEM spam mark sync, and remote blocklist feed subscriptions.
- **AirCall Rebranding**: Unified user-facing iOS and Android display branding under **AirCall** while preserving `CellBridge` wire-protocol compatibility.

---

## [1.0.0] - 2026-11-16

### Added
- **Android 13+ Universal Multi-OEM Gateway (`android/`)**:
  - 3-tier pure digital call audio engine (`MODE_CALL_REDIRECT` / `TYPE_TELEPHONY` / `INCALL_REDIRECT_COMPAT`) with `HiddenApiBypass` and AEC/NS-off WebRTC `JavaAudioDeviceModule`.
  - Companion `BridgeInCallService` and optional headless `ROLE_DIALER` (`HeadlessInCallService`) with Dual-SIM & eSIM (`subId` / `ICCID`) call control, hold, and DTMF.
  - Multi-OEM polarity-aware battery charge bypass (`ChargeControlCatalog`, 45%–55% hysteresis + 42.0 °C emergency cutoff), 180s airplane-mode baseband watchdog, and priority-max SMS / Flash SMS / WAP Push + `ContentObserver` OTP receiver.
  - Universal Magisk / KernelSU / APatch `priv-app` module with dynamic vendor SELinux rule detection and OEM background-killer exemptions.
- **Single-Binary Go Relay & Zero-Knowledge Push Proxy (`server/`)**:
  - TLS 1.3 WebSocket control plane (Protobuf v3 + canonical JSON), `--auto-init` zero-config PKI, `/api/v1/enroll` OTA device pairing with terminal UTF-8 QR banners, and SQLite WAL persistence.
  - `pion/webrtc/v4` zero-transcode Opus RTP bridge + embedded `pion/turn/v4` server.
  - Stateless zero-knowledge `cellbridge-server push-relay` and direct `.p8` HTTP/2 APNs sender with `AES-256-GCM` sealed VoIP, SMS, and system alert payloads.
- **iOS 17.4+ Swift 6 Client & Notification Extension (`ios/`)**:
  - Adaptive `CallKit` (Global) and `LiveCommunicationKit` (China `CH/A`) call engine with strict manual `RTCAudioSession` lifecycle management.
  - `NotificationServiceExt` local `AES-256-GCM` SMS decryption, shared SQLite WAL persistence, and 4–8 digit lock-screen OTP extraction with quick reply.
