import AVFAudio
import Foundation

public enum CallUIModePreference: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case callKit = "callkit"
    case liveCommunicationKit = "live_communication_kit"

    public var title: String {
        switch self {
        case .auto: "自动识别 (国行 CH/A 自动启用 LCK)"
        case .callKit: "强制 CallKit (外版系统电话体验)"
        case .liveCommunicationKit: "强制 LiveCommunicationKit (国行合规灵动岛)"
        }
    }

    private static let hardwareCallKitRestrictedKey = "aircall_callkit_hardware_restricted"

    public static func markHardwareCallKitRestricted() {
        UserDefaults.standard.set(true, forKey: hardwareCallKitRestrictedKey)
    }

    public func resolvedBackendIsLiveCommunicationKit() -> Bool {
        switch self {
        case .callKit:
            return false
        case .liveCommunicationKit:
            return true
        case .auto:
            if UserDefaults.standard.bool(forKey: Self.hardwareCallKitRestrictedKey) {
                return true
            }
            // Default to LiveCommunicationKit when region is mainland China (CN) to avoid CallKit restrictions
            let region = Locale.current.region?.identifier ?? ""
            return region.uppercased() == "CN"
        }
    }
}

public protocol CallUIEventsDelegate: AnyObject {
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidAnswerCall uuid: UUID)
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidEndCall uuid: UUID)
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidStartOutgoingCall uuid: UUID, handle: String)
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidSetMuted muted: Bool, for uuid: UUID)
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidSetHeld onHold: Bool, for uuid: UUID)
    func callUIAdapter(_ adapter: any CallUIAdapter, userDidPlayDTMF digits: String, for uuid: UUID)
    func callUIAdapter(_ adapter: any CallUIAdapter, didActivateAudioSession audioSession: AVAudioSession)
    func callUIAdapter(_ adapter: any CallUIAdapter, didDeactivateAudioSession audioSession: AVAudioSession)
    func callUIAdapterDidReset(_ adapter: any CallUIAdapter)
}

public protocol CallUIAdapter: AnyObject, Sendable {
    var backendName: String { get }
    var wireModeIdentifier: String { get }
    var eventsDelegate: (any CallUIEventsDelegate)? { get set }

    func reportIncomingCall(
        uuid: UUID,
        callerNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    )

    func startOutgoingCall(
        uuid: UUID,
        calleeNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    )
    func updateDisplayName(uuid: UUID, number: String, displayName: String)
    func reportOutgoingCallConnecting(uuid: UUID)
    func reportOutgoingCallConnected(uuid: UUID)
    func reportRemoteCallEnded(uuid: UUID, isCancelledBeforeAnswer: Bool)
    func requestLocalAnswerCall(uuid: UUID)
    func requestLocalEndCall(uuid: UUID)
    func requestSetMuted(uuid: UUID, muted: Bool)
    func requestSetHeld(uuid: UUID, onHold: Bool)
    func invalidate()
}
