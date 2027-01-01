# Security Policy

AirCall handles live cellular voice streams, carrier SMS / banking OTP codes, and privileged root execution on Android 13+ gateways. Security, cryptographic isolation, and zero-knowledge privacy are foundational requirements of the project.

---

## Supported Versions

Security fixes are applied to the latest release line and the `main` branch:

| Version | Supported |
| :--- | :--- |
| `main` / `1.1.x` | Yes |
| `< 1.1.0` | No (please upgrade to the latest release) |

---

## Cryptographic & Trust Architecture

AirCall is designed so that **only your self-hosted server and your own paired devices** hold plaintext access to calls, SMS messages, and device controls:

| Trust Boundary | Mechanism | Security Guarantee |
| :--- | :--- | :--- |
| **Android ↔ Self-Hosted Server** | TLS 1.3 + Per-Device ECDSA P-256 mTLS (`CN=android-<device_id>`) | Compromising or retiring one Android gateway never exposes other devices; individual certificates can be revoked immediately via `cellbridge-server devices revoke`. |
| **iPhone ↔ Self-Hosted Server** | TLS 1.3 (SHA-256 Root CA pinning / Dual-CA) + Per-Device Ed25519 Signed JWT | Resistant to rogue public CA issuance on self-hosted IP endpoints while supporting public Let's Encrypt certificates when configured. |
| **CN ↔ Global Node Federation** | TLS 1.3 mTLS (`/ws/peer`) with `Org = CellBridge Cluster Peer` leaf certificate | Only nodes initialized from an authorized `cluster export` bundle can join the peer trunk or receive state snapshots and live RTP frames. |
| **WebRTC Voice Media** | DTLS-SRTP (`pion/webrtc/v4`) + Short-Lived HMAC-SHA1 TURN Credentials | End-to-end encrypted in transit over `:3479/udp`, `:8443/tcp` (ICE-TCP), and `:3478/udp` (TURN); TURN credentials expire automatically. |
| **Push Notifications (`push-relay` & APNs)** | Pre-shared 256-bit `AES-256-GCM` (`nonce[12] \|\| ciphertext \|\| tag[16]`) | `encrypted_voip`, `encrypted_sms`, and `encrypted_alert` are sealed before leaving your server. Neither `push-relay` nor Apple APNs can read caller IDs, SDP offers, SMS text, or OTP digits. |
| **Call Shield Contact Matching** | Salted truncated digest `SHA-256("cb-contact:" + normalizedNumber)[:16]` | iPhone Contacts are never uploaded in plaintext; caller display names are resolved locally on iOS. |
| **Phase 0 Android Debug Receiver** | Protected by `android.permission.DUMP` | Only `adb shell` / privileged `system` UID can invoke `ACTION_PHASE0_*` broadcasts; third-party Android apps cannot trigger calls or audio probes. |

---

## Operational Hardening Checklist

When running AirCall in production, verify the following:

1. **Keep Android mTLS Enabled**: Leave `CELLBRIDGE_REQUIRE_ANDROID_MTLS` at its default (`true` whenever TLS and a client CA are configured). Only disable it if you terminate TLS at a trusted L7 reverse proxy, and configure `CELLBRIDGE_TRUSTED_PROXIES` accurately.
2. **Protect `/data` and `cluster-bundle.json`**: `<data-dir>/certs/` and exported `cluster-bundle.json` files contain your Root CA private key (`ca.key`), Ed25519 signing key (`ios-ed25519.key`), and 32-byte `AES-256-GCM` push key. Restrict permissions to `0600`/`0700` and delete temporary `cluster-bundle.json` files immediately after `cluster join`.
3. **Never Expose `--insecure-ws` to the Public Internet**: `--insecure-ws` disables TLS and is strictly intended for encrypted overlay networks such as WireGuard or Tailscale.
4. **Revoke Lost Devices Immediately**: Run `cellbridge-server devices revoke <device_id>` if a paired phone is lost or decommissioned.

---

## Reporting a Vulnerability

**Please do NOT open a public GitHub issue for suspected security vulnerabilities** (such as authentication bypasses, mTLS/JWT verification flaws, cryptographic weaknesses, Android privilege escalation via exported components, or push-relay abuse vectors).

Instead, please report vulnerabilities privately through **[GitHub Private Vulnerability Reporting](https://github.com/Chiiz0/AirCall/security/advisories/new)** on this repository.

Please include:
1. Affected component(s) (`server/`, `android/`, `ios/`, or `proto/`) and commit SHA or release tag.
2. A clear reproduction path or proof-of-concept.
3. Expected security impact and any suggested remediation.

We aim to acknowledge vulnerability reports within **72 hours** and coordinate a fix and advisory before public disclosure.
