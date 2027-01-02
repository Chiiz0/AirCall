# AirCall

**English** · [简体中文](README.zh-CN.md)　[![CI](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml/badge.svg)](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml) [![MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Leave your SIMs in an Android phone and carry your iPhone.** Take calls, choose a line for outgoing calls and texts, and copy verification codes on your iPhone. AirCall supports dual SIM and eSIM, even when the phones are on different networks.

The Android phone connects to your carrier. A server you run relays calls and messages to the iPhone. Keep the Android phone powered on, online and in cellular coverage. Your carrier’s usual rates apply to the line you use.

[Quick start](#quick-start) · [Deployment](docs/deployment.md) · [Audio troubleshooting](docs/outbound-audio.md) · [Security](SECURITY.md)

## On your iPhone

<table>
  <thead>
    <tr>
      <th width="25%" align="center">Choose a line</th>
      <th width="25%" align="center">Manage a call</th>
      <th width="25%" align="center">Read a code</th>
      <th width="25%" align="center">Screen calls</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/air-dial.png" alt="Dialer with signal strength for both SIMs" /></td>
      <td><img src="docs/screenshots/air-call.jpg" alt="Mute, hold, speaker and keypad controls" /></td>
      <td><img src="docs/screenshots/air-inbox.png" alt="SMS inbox with line badges and a copy-code button" /></td>
      <td><img src="docs/screenshots/air-shield.png" alt="Per-line screening rules and blocked calls" /></td>
    </tr>
  </tbody>
</table>

- **Calls** — Check signal strength before dialing. Put a call on hold, switch to speaker, enter an extension or minimize the call to check a message. AirCall integrates with CallKit and supports LiveCommunicationKit on mainland China models.
- **Messages** — Search by contact, number or message text. Switch the sending SIM, keep a draft in each conversation and copy a verification code from the inbox.
- **Call screening** — Allow new callers on your work line while screening them on your personal line. Set quiet hours, allow specific numbers, block numbers or prefixes, and review why a call was blocked.
- **Gateway status** — Check the Android phone’s battery, temperature and signal remotely. Supported devices can pause and resume charging automatically.

## On the iPhone Duo inner display

<table>
  <thead>
    <tr>
      <th width="50%" align="center">Recent calls beside the dialer</th>
      <th width="50%" align="center">Conversations beside the current thread</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/duo-dial.png" alt="iPhone Duo with recent calls and the dual-SIM keypad" /></td>
      <td><img src="docs/screenshots/duo-sms.png" alt="iPhone Duo with the inbox, current conversation and line selector" /></td>
    </tr>
  </tbody>
</table>

Fold the phone to continue the same conversation with your draft and sending line intact. When partially open, caller information and controls occupy separate panes. On ProMotion displays, iOS adjusts the refresh rate for scrolling and transitions.

<details>
<summary>See in-call controls and gateway status on Duo</summary>

<table>
  <thead>
    <tr>
      <th width="50%" align="center">Caller and controls</th>
      <th width="50%" align="center">Signal, battery and temperature</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/duo-call.jpg" alt="In-call controls on the inner display" /></td>
      <td><img src="docs/screenshots/duo-gateway.png" alt="Gateway overview and device details" /></td>
    </tr>
  </tbody>
</table>

</details>

Screenshots show the Chinese interface on the iOS 27.2 iPhone Air and iPhone Duo simulators. Contacts, messages and calls are simulated.

## Quick start

**Just exploring?** Once the iOS client is installed, open Gateway (网关) → Node addresses and credentials (节点地址与证书密钥) → Demo and debugging (演示与调试). Turn on offline demo mode (离线功能演示模式) and go back. You can browse sample data without pairing. Avoid placing calls in demo mode.

| What you need | What it does |
| --- | --- |
| Rooted Android 13+ phone | Holds the active SIM or eSIM. Use a spare phone if possible. The module can take over the default dialer and call screening roles. |
| Server reachable by both phones | Runs the relay. Start with one Docker Compose node. A second regional node is optional. |
| iPhone running iOS 17.4+ | Building from source requires a Mac, Xcode and your own signing configuration. Use the [iOS 27.1 SDK or later](https://developer.apple.com/iphone-duo/prepare/) for full iPhone Duo support. |

### 1. Start the relay

Allow inbound TCP `8443` for pairing and signaling, UDP `3479` for voice, and UDP `3478` plus `49152–49252` for TURN. Replace the example IP with your server’s public IPv4 address.

```bash
git clone https://github.com/Chiiz0/AirCall.git
cd AirCall
export CELLBRIDGE_PUBLIC_IP=203.0.113.10
docker compose up -d --build
docker compose logs --no-log-prefix cellbridge-server
```

The first run prints a QR code, link and pairing code. The code lasts 24 hours and can be redeemed once by Android and once by iOS. The link and QR code include the certificate fingerprint. Keep them and the logs private. Save `CELLBRIDGE_PUBLIC_IP` in the repository’s local `.env` file before restarting Compose from another shell.

Two relays prefer [QUIC DATAGRAM for inter-node audio](docs/deployment.md#quic-节点间语音) by default. After the relays authenticate over WSS, each listens on UDP `3480`. Restrict access to the other node’s IPv4 address and publish that port manually in Compose. WSS carries signaling and audio fallback. Set `CELLBRIDGE_PEER_QUIC_LISTEN=off` for WSS only. A standalone relay leaves this port unused.

### 2. Pair Android

Get `CellBridge-Magisk-*.zip` from [Releases](https://github.com/Chiiz0/AirCall/releases) or run `make release-android` in the repository root to build `android/build/cellbridge-android-magisk.zip`. Install the module with Magisk, KernelSU or APatch and reboot. Open AirCall and paste the pairing link or enter the server address and code.

Call audio capture, microphone injection and charging controls depend on the device and firmware. Check [two-way audio](docs/outbound-audio.md) before relying on the gateway.

### 3. Connect the iPhone

1. Open [CellBridge.xcodeproj](ios/CellBridge.xcodeproj) in Xcode. Assign your team and matching bundle IDs to `CellBridgeApp` and `NotificationServiceExt`. Give them the same App Group and Keychain access group. Update `appGroupIdentifier` in [SharedKeychain.swift](ios/CellBridgeApp/Shared/SharedKeychain.swift).
2. Keep Push Notifications and Time Sensitive Notifications enabled for the app. Run `CellBridgeApp` on the iPhone. Under Gateway (网关), choose Scan to pair (扫码配对) and scan the relay’s QR code.
3. Check that the gateway is online and the lines match your SIMs. Try a test message. **Lock-screen calls and notifications require push setup.** Configure APNs credentials for your signed app or a compatible push relay. See [section 6 of the deployment guide](docs/deployment.md#6-苹果推送服务配置二选一).

<details>
<summary>Pair more devices, revoke access and build locally</summary>

Run these commands from the repository root. New codes expire after 30 minutes by default.

```bash
docker compose exec cellbridge-server /usr/local/bin/cellbridge-server enroll
docker compose exec cellbridge-server /usr/local/bin/cellbridge-server devices list
```

If a device is lost, verify its ID and [revoke that device](docs/deployment.md). Preserve the `cellbridge_data` volume to keep pairing information and message history.

For local development, install Go 1.26+, JDK 17, Android SDK 34 and Xcode as needed. Use `make server`, `make release-android` or `make ios` to build each component. The iOS target builds for the simulator without signing. Run `make test` for all three test suites.

</details>

## Data and privacy

- Your relay stores SMS bodies, numbers and call history in SQLite. Protect the host, keys, logs and backups. The relay encrypts call and SMS push payloads for the iPhone to decrypt.
- Contact names resolve locally. Screening unknown callers syncs hashes of contact numbers. An optional external lookup webhook receives the incoming phone number when queried.
- Opening Gateway while paired and outside a call queries `ezip.net.cn` for public IP and region to suggest a relay node. The request contains no pairing credentials.

[Architecture](docs/architecture.md) · [Deployment and federation](docs/deployment.md) · [Audio troubleshooting](docs/outbound-audio.md) · [Report a vulnerability](SECURITY.md) · [Contribute](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE)
