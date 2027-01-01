# Contributing to AirCall

Thank you for your interest in contributing to **AirCall**! Whether you are reporting an Android ROM quirk, adding a new OEM battery charge-bypass sysfs node, improving WebRTC reliability, or refining the iOS client, contributions are welcome.

---

## 1. Read the Hardware & Protocol Invariants First

AirCall bridges privileged Android 13+ telephony audio, a Go WebRTC B2BUA relay, and iOS `PushKit` / `CallKit` / `LiveCommunicationKit`. Subtle mistakes in audio routing or VoIP push handling can cause silent calls or cause iOS to terminate and blacklist VoIP pushes.

Before modifying code, **always read [`AGENTS.md`](AGENTS.md)** and make sure your changes obey these non-negotiable invariants:

- **Android Audio (`android/.../audio/`)**:
  - Never use legacy `tinymix` / `tinyalsa` shell commands or mix `VOICE_CALL` combined uplink+downlink sources into live WebRTC calls.
  - Preserve the 3-tier digital audio architecture (`MODE_CALL_REDIRECT` → `TYPE_TELEPHONY` → `INCALL_REDIRECT_COMPAT`), keep `TelecomRingbackRoute` UID `1000` isolation intact, keep WebRTC AEC/NS disabled on digital streams, and always restore `AudioManager.MODE_NORMAL` on teardown.
- **Magisk / KernelSU / APatch Module (`android/magisk-module/`)**:
  - Keep base `sepolicy.rule` strictly limited to universal AOSP SELinux types; detect and append vendor-specific SELinux types dynamically inside `customize.sh`.
- **iOS PushKit & Audio Session (`ios/`)**:
  - Never send a second VoIP push (`apns-push-type: voip`) for the same call or to cancel a ringing call (early caller hangup must travel via WebSocket `call.hangup(REMOTE_CANCEL)` or `SyncSnapshot`).
  - Inside `pushRegistry(_:didReceiveIncomingPushWith:for:completion:)`, synchronously decrypt in memory and report to `CallKit` or `LiveCommunicationKit` before `completion()` returns.
  - Keep `RTCAudioSession.sharedInstance().useManualAudio = true` locked; toggle `isAudioEnabled` strictly inside `didActivate` and `didDeactivate`.

---

## 2. Development Environment Setup

### Prerequisites
- **Go** `1.24+` (CGO is not required; pure-Go SQLite is used)
- **Protocol Buffers Compiler (`protoc`)** + `protoc-gen-go` (only needed when editing `proto/cellbridge/v1/bridge.proto`)
- **JDK 17** + **Android SDK** (`API 33+`)
- **Xcode 16.4+** with **Swift 6** toolchain (on macOS, for `ios/`)

### Monorepo Build & Test Workflow

```bash
# 1. Run all automated tests across Go (-race), Android (JUnit), and iOS (Swift 6 CoreTests):
make test

# 2. Regenerate Protobuf bindings if you modified proto/cellbridge/v1/bridge.proto:
make proto

# 3. Build all three components:
make server
make android magisk
make ios
```

You can also run each platform's test suite independently:

```bash
make test-server   # cd server && go test -v -race ./...
make test-android  # cd android && ./gradlew testDebugUnitTest
make test-ios      # cd ios/CoreTests && swift test
```

---

## 3. Contributing New Android Device / ROM Support

Adding or refining support for an Android 13+ device is one of the highest-impact ways to help the community:

1. **Battery Charge-Bypass Nodes**:
   - Inspect [`HardwareGuardian.kt`](android/app/src/main/java/com/cellbridge/agent/hardware/HardwareGuardian.kt) (`ChargeControlCatalog`).
   - Verify the exact sysfs path and polarity (`enableVal` vs `disableVal` — e.g. `1`/`0` for `charging_enabled` vs inverted `0`/`1` for `input_suspend` or `charge_disable`).
2. **Digital Call Audio Verification**:
   - Run the standalone Phase 0 ADB audio probe documented in [`docs/outbound-audio.md`](docs/outbound-audio.md) to verify clean `VOICE_DOWNLINK` capture, uplink tone injection, and silent physical speaker behavior before opening a PR.
   - If you do not have a patch yet, open a **Device Compatibility Report** issue with your device model, SoC, ROM version, and audio strategy findings.

---

## 4. Commit & Pull Request Guidelines

- Follow **Conventional Commits** for commit titles:
  - `feat(server): ...`, `fix(android): ...`, `fix(ios): ...`, `docs: ...`, `test(relay): ...`, `chore(ci): ...`
- Keep pull requests focused on a single logical change whenever possible.
- Ensure `make test` passes locally and CI checks (`server-go`, `android-gateway`, `ios-client`) are green.
- Never commit real certificates, `.p8` APNs keys, pairing tokens, `cluster-bundle.json` exports, or personal phone numbers/IMSI/ICCID identifiers.

By contributing to AirCall, you agree that your contributions will be licensed under the [MIT License](LICENSE).
