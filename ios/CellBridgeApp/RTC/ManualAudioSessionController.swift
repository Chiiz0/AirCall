import AVFAudio
import Foundation
#if canImport(WebRTC)
import WebRTC
#endif

/// Prevents the classic iOS CallKit/LiveCommunicationKit + WebRTC audio session deadlock
/// ("both parties hear silence after answering") by enforcing manual audio lifecycle locks.
public final class ManualAudioSessionController: @unchecked Sendable {
    public static let shared = ManualAudioSessionController()

    private let lock = NSLock()
    private(set) public var isCallAudioActive: Bool = false
    private var desiredSpeakerphone: Bool = false
    public var onSpeakerStateChanged: (@Sendable (Bool) -> Void)?

    private init() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleRouteChange(note)
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleInterruption(note)
        }
    }

    /// Must be invoked once at App launch when initializing WebRTC.
    public func configureManualLockAtLaunch() {
        lock.lock()
        defer { lock.unlock() }

        #if canImport(WebRTC)
        let webRTCConfig = RTCAudioSessionConfiguration.webRTC()
        webRTCConfig.category = AVAudioSession.Category.playAndRecord.rawValue
        webRTCConfig.mode = AVAudioSession.Mode.voiceChat.rawValue
        webRTCConfig.categoryOptions = [.allowBluetooth, .allowBluetoothA2DP]
        RTCAudioSessionConfiguration.setWebRTC(webRTCConfig)

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = true
        rtcAudioSession.isAudioEnabled = false
        try? rtcAudioSession.setCategory(
            AVAudioSession.Category.playAndRecord,
            mode: AVAudioSession.Mode.voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP]
        )
        rtcAudioSession.unlockForConfiguration()
        #else
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
        #endif
    }

    /// Invoked EXCLUSIVELY inside `CXProviderDelegate.provider(_:didActivate:)`
    /// or `ConversationManagerDelegate.conversationManager(_:didActivate:)`.
    public func handleSystemDidActivate(_ audioSession: AVAudioSession) {
        lock.lock()
        let speakerOn = desiredSpeakerphone

        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.audioSessionDidActivate(audioSession)
        rtcAudioSession.lockForConfiguration()
        try? rtcAudioSession.setCategory(
            AVAudioSession.Category.playAndRecord,
            mode: AVAudioSession.Mode.voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP]
        )
        try? rtcAudioSession.setPreferredIOBufferDuration(0.02) // 20ms Opus frame alignment
        try? rtcAudioSession.setPreferredSampleRate(48_000)
        try? rtcAudioSession.overrideOutputAudioPort(speakerOn ? .speaker : .none)
        rtcAudioSession.unlockForConfiguration()
        rtcAudioSession.isAudioEnabled = true
        #else
        try? audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
        try? audioSession.setPreferredIOBufferDuration(0.02)
        try? audioSession.setPreferredSampleRate(48_000)
        try? audioSession.overrideOutputAudioPort(speakerOn ? .speaker : .none)
        #endif
        isCallAudioActive = true
        lock.unlock()
        logAudioRoute("didActivate")
    }

    /// Invoked IMMEDIATELY inside `CXProviderDelegate.provider(_:didDeactivate:)`
    /// or `ConversationManagerDelegate.conversationManager(_:didDeactivate:)`.
    public func handleSystemDidDeactivate(_ audioSession: AVAudioSession) {
        lock.lock()

        isCallAudioActive = false
        desiredSpeakerphone = false
        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.isAudioEnabled = false
        rtcAudioSession.audioSessionDidDeactivate(audioSession)
        #endif
        lock.unlock()
        logAudioRoute("didDeactivate")
    }

    /// Invoked if `CXProvider` or `ConversationManager` resets (`callservicesd` / `mediaserverd` restart).
    public func handleProviderDidReset() {
        lock.lock()
        isCallAudioActive = false
        desiredSpeakerphone = false
        #if canImport(WebRTC)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        #endif
        lock.unlock()
        logAudioRoute("reset")
    }

    private func logAudioRoute(_ event: String) {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        NSLog("AirCallAudio %@ output=%@ volume=%.2f rate=%.0f", event,
              outputs.isEmpty ? "none" : outputs, session.outputVolume, session.sampleRate)
    }

    public func setSpeakerphone(_ enabled: Bool) {
        lock.lock()
        desiredSpeakerphone = enabled
        lock.unlock()

        let session = AVAudioSession.sharedInstance()
        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        try? rtcAudioSession.overrideOutputAudioPort(enabled ? .speaker : .none)
        rtcAudioSession.unlockForConfiguration()
        #else
        try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
        #endif
    }

    private func handleRouteChange(_ note: Notification) {
        let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        lock.lock()
        let active = isCallAudioActive
        let wasSpeaker = desiredSpeakerphone
        // When AirPods / CarPlay / wired headphones connect mid-call, yield forced bottom-speaker override automatically!
        if active && reason == .newDeviceAvailable && wasSpeaker {
            desiredSpeakerphone = false
            lock.unlock()
            #if canImport(WebRTC)
            let rtcAudioSession = RTCAudioSession.sharedInstance()
            rtcAudioSession.lockForConfiguration()
            try? rtcAudioSession.overrideOutputAudioPort(.none)
            rtcAudioSession.unlockForConfiguration()
            #else
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
            #endif
            logAudioRoute("routeChanged")
            onSpeakerStateChanged?(false)
            return
        }
        lock.unlock()

        if active {
            logAudioRoute("routeChanged")
            let speakerActiveNow = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                $0.portType == .builtInSpeaker
            }
            onSpeakerStateChanged?(speakerActiveNow)
        }
    }

    private func handleInterruption(_ note: Notification) {
        let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        guard let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:)),
              type == .ended else {
            return
        }
        lock.lock()
        let active = isCallAudioActive
        let speakerOn = desiredSpeakerphone
        lock.unlock()
        // Restore routing only. The system's didActivate callback exclusively enables WebRTC audio.
        guard active else { return }
        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        try? rtcAudioSession.overrideOutputAudioPort(speakerOn ? .speaker : .none)
        rtcAudioSession.unlockForConfiguration()
        #else
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(speakerOn ? .speaker : .none)
        #endif
        logAudioRoute("interruptionEnded")
    }
}
