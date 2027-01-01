## Summary

<!-- Briefly describe what this PR changes and why. Link any related issue (e.g. Closes #123). -->

## Affected Components

- [ ] `proto/` — Protobuf v3 schema (`make proto` regenerated)
- [ ] `server/` — Go relay, WebRTC/TURN media, federation, Call Shield, or push-relay
- [ ] `android/` — Android 13+ gateway app or `magisk-module/`
- [ ] `ios/` — Swift 6 iOS client, `NotificationServiceExt`, or `CoreTests`
- [ ] `docs/` — Documentation, deployment scripts, or CI workflows

## Invariant & Safety Checklist (`AGENTS.md`)

- [ ] **Android Audio**: No `tinymix` / `tinyalsa` commands or live `VOICE_CALL` mixed-source regressions; `AudioManager.MODE_NORMAL` restored on teardown.
- [ ] **Magisk SELinux**: Base `sepolicy.rule` contains only universal AOSP types (vendor-specific types probed dynamically in `customize.sh`).
- [ ] **iOS PushKit & Audio**: Strictly single VoIP push per inbound call; synchronous CallKit / LiveCommunicationKit report before `completion()`; `RTCAudioSession` manual audio lock preserved.
- [ ] **Secrets Hygiene**: No private keys, `.p8` credentials, tokens, or personal phone numbers committed.

## Verification

- [ ] `make test-server` (`go test -v -race ./...`)
- [ ] `make test-android` (`./gradlew testDebugUnitTest`)
- [ ] `make test-ios` (`cd ios/CoreTests && swift test`)
- [ ] Tested on real hardware (optional — list device model / ROM / iOS version below):
