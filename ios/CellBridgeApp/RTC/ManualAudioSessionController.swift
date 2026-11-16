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

    private init() {}

    /// Must be invoked once at App launch when initializing WebRTC.
    public func configureManualLockAtLaunch() {
        lock.lock()
        defer { lock.unlock() }

        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = true
        rtcAudioSession.isAudioEnabled = false
        try? rtcAudioSession.setCategory(
            AVAudioSession.Category.playAndRecord,
            mode: AVAudioSession.Mode.voiceChat,
            options: [.allowBluetoothHFP, .allowBluetoothA2DP]
        )
        rtcAudioSession.unlockForConfiguration()
        #else
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
        #endif
    }

    /// Invoked EXCLUSIVELY inside `CXProviderDelegate.provider(_:didActivate:)`
    /// or `ConversationManagerDelegate.conversationManager(_:didActivate:)`.
    public func handleSystemDidActivate(_ audioSession: AVAudioSession) {
        lock.lock()
        defer { lock.unlock() }

        try? audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
        try? audioSession.setPreferredIOBufferDuration(0.02) // 20ms Opus frame alignment
        try? audioSession.setPreferredSampleRate(48_000)

        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.audioSessionDidActivate(audioSession)
        rtcAudioSession.isAudioEnabled = true
        #endif
        isCallAudioActive = true
    }

    /// Invoked IMMEDIATELY inside `CXProviderDelegate.provider(_:didDeactivate:)`
    /// or `ConversationManagerDelegate.conversationManager(_:didDeactivate:)`.
    public func handleSystemDidDeactivate(_ audioSession: AVAudioSession) {
        lock.lock()
        defer { lock.unlock() }

        isCallAudioActive = false
        #if canImport(WebRTC)
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.isAudioEnabled = false
        rtcAudioSession.audioSessionDidDeactivate(audioSession)
        #endif
    }

    public func setSpeakerphone(_ enabled: Bool) {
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
}
