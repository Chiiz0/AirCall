import AVFAudio
import CryptoKit
import Foundation

public struct ActiveCallSession: Equatable, Sendable {
    public let uuid: UUID
    public let callID: String
    public let remoteNumber: String
    public let simLabel: String
    public let subID: Int32
    public let isOutgoing: Bool
    public var pendingSDPOffer: String?
    public var state: CallStateWire
    public var isMuted: Bool
    public var isSpeakerOn: Bool
    public var connectedAt: Date?
}

public protocol CallUIManagerDelegate: AnyObject {
    func callUIManagerDidAcceptIncomingCall(_ session: ActiveCallSession)
    func callUIManagerDidRejectOrHangupCall(_ session: ActiveCallSession, wasAnswered: Bool)
    func callUIManagerDidStartOutgoingCall(_ session: ActiveCallSession)
    func callUIManagerDidToggleMute(_ muted: Bool, for session: ActiveCallSession)
    func callUIManagerDidSendDTMF(_ digits: String, for session: ActiveCallSession)
}

/// Central call UI coordinator abstracting `CallKit` and `LiveCommunicationKit`.
public final class CallUIManager: CallUIEventsDelegate, @unchecked Sendable {
    public weak var delegate: (any CallUIManagerDelegate)?

    private let lock = NSLock()
    private var adapter: any CallUIAdapter
    private var sessionsByUUID: [UUID: ActiveCallSession] = [:]
    private var uuidByCallID: [String: UUID] = [:]

    public var onSessionUpdated: (@Sendable (ActiveCallSession?) -> Void)?

    public init(preference: CallUIModePreference = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto) {
        if preference.resolvedBackendIsLiveCommunicationKit() {
            self.adapter = LiveCommunicationKitAdapter()
        } else {
            self.adapter = CallKitAdapter()
        }
        self.adapter.eventsDelegate = self
    }

    public var activeBackendName: String {
        lock.lock()
        defer { lock.unlock() }
        return adapter.backendName
    }

    public func updateModePreference(_ preference: CallUIModePreference) {
        SharedKeychain.callUIModeRaw = preference.rawValue
        lock.lock()
        let nextAdapter: any CallUIAdapter = preference.resolvedBackendIsLiveCommunicationKit()
            ? LiveCommunicationKitAdapter()
            : CallKitAdapter()
        nextAdapter.eventsDelegate = self
        self.adapter = nextAdapter
        lock.unlock()
    }

    /// Synchronously initiates system incoming call reporting on the immediate PushKit runloop turn.
    /// Deduplicates if WebSocket and PushKit deliver the same `callID`.
    public func reportIncomingCallSynchronously(
        callID: String,
        callerNumber: String,
        callerName: String?,
        simLabel: String,
        subID: Int32,
        sdpOffer: String?,
        completion: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        if let existingUUID = uuidByCallID[callID], var existing = sessionsByUUID[existingUUID] {
            if let sdpOffer, !sdpOffer.isEmpty {
                existing.pendingSDPOffer = sdpOffer
                sessionsByUUID[existingUUID] = existing
                notifySessionLocked()
            }
            lock.unlock()
            completion()
            return
        }

        let uuid = Self.deterministicUUID(for: callID)
        let displayTitle: String
        if let callerName, !callerName.isEmpty {
            displayTitle = "[\(simLabel)] \(callerName) (\(callerNumber))"
        } else {
            displayTitle = "[\(simLabel)] \(callerNumber)"
        }

        let session = ActiveCallSession(
            uuid: uuid,
            callID: callID,
            remoteNumber: callerNumber,
            simLabel: simLabel,
            subID: subID,
            isOutgoing: false,
            pendingSDPOffer: sdpOffer,
            state: .iosRinging,
            isMuted: false,
            isSpeakerOn: false,
            connectedAt: nil
        )
        sessionsByUUID[uuid] = session
        uuidByCallID[callID] = uuid
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        currentAdapter.reportIncomingCall(
            uuid: uuid,
            callerNumber: callerNumber,
            displayName: displayTitle
        ) { _ in
            completion()
        }
    }

    public func startOutgoingCall(calleeNumber: String, subID: Int32, simLabel: String) -> ActiveCallSession {
        let callID = UUID().uuidString.lowercased()
        let uuid = Self.deterministicUUID(for: callID)
        let session = ActiveCallSession(
            uuid: uuid,
            callID: callID,
            remoteNumber: calleeNumber,
            simLabel: simLabel,
            subID: subID,
            isOutgoing: true,
            pendingSDPOffer: nil,
            state: .dialing,
            isMuted: false,
            isSpeakerOn: false,
            connectedAt: nil
        )

        lock.lock()
        sessionsByUUID[uuid] = session
        uuidByCallID[callID] = uuid
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        currentAdapter.startOutgoingCall(
            uuid: uuid,
            calleeNumber: calleeNumber,
            displayName: "[\(simLabel)] \(calleeNumber)"
        )
        return session
    }

    public func handleRemoteCallStateChanged(callID: String, state: CallStateWire) {
        lock.lock()
        guard let uuid = uuidByCallID[callID], var session = sessionsByUUID[uuid] else {
            lock.unlock()
            return
        }
        session.state = state
        let becameActive = (state == .active && session.connectedAt == nil)
        if becameActive {
            session.connectedAt = Date()
        }
        sessionsByUUID[uuid] = session
        let currentAdapter = adapter
        let isOut = session.isOutgoing
        notifySessionLocked()
        lock.unlock()

        if becameActive && isOut {
            currentAdapter.reportOutgoingCallConnected(uuid: uuid)
        }
    }

    /// Terminates ringing or active call when remote caller cancels (`REMOTE_CANCEL`) or hangs up.
    public func handleRemoteHangup(callID: String, reason: HangupReasonWire) {
        lock.lock()
        let targetUUID = uuidByCallID[callID] ?? Self.deterministicUUID(for: callID)
        let removed = sessionsByUUID.removeValue(forKey: targetUUID)
        uuidByCallID.removeValue(forKey: callID)
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        let cancelledEarly = (reason == .remoteCancel || reason == .parkingTimeout || removed?.connectedAt == nil)
        currentAdapter.reportRemoteCallEnded(uuid: targetUUID, isCancelledBeforeAnswer: cancelledEarly)
    }

    public func hangupActiveCallLocally() {
        lock.lock()
        guard let first = sessionsByUUID.values.first else {
            lock.unlock()
            return
        }
        let currentAdapter = adapter
        lock.unlock()
        currentAdapter.requestLocalEndCall(uuid: first.uuid)
    }

    public func setMutedLocally(_ muted: Bool) {
        lock.lock()
        guard var first = sessionsByUUID.values.first else {
            lock.unlock()
            return
        }
        first.isMuted = muted
        sessionsByUUID[first.uuid] = first
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()
        currentAdapter.requestSetMuted(uuid: first.uuid, muted: muted)
    }

    public func setSpeakerLocally(_ speakerOn: Bool) {
        lock.lock()
        if var first = sessionsByUUID.values.first {
            first.isSpeakerOn = speakerOn
            sessionsByUUID[first.uuid] = first
            notifySessionLocked()
        }
        lock.unlock()
        ManualAudioSessionController.shared.setSpeakerphone(speakerOn)
    }

    // MARK: - CallUIEventsDelegate

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidAnswerCall uuid: UUID) {
        lock.lock()
        guard var session = sessionsByUUID[uuid] else {
            lock.unlock()
            return
        }
        session.state = .active
        session.connectedAt = Date()
        sessionsByUUID[uuid] = session
        notifySessionLocked()
        lock.unlock()
        delegate?.callUIManagerDidAcceptIncomingCall(session)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidEndCall uuid: UUID) {
        lock.lock()
        guard let session = sessionsByUUID.removeValue(forKey: uuid) else {
            lock.unlock()
            return
        }
        uuidByCallID.removeValue(forKey: session.callID)
        let wasAnswered = (session.connectedAt != nil)
        notifySessionLocked()
        lock.unlock()
        delegate?.callUIManagerDidRejectOrHangupCall(session, wasAnswered: wasAnswered)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidStartOutgoingCall uuid: UUID, handle: String) {
        lock.lock()
        let session = sessionsByUUID[uuid]
        lock.unlock()
        if let session {
            delegate?.callUIManagerDidStartOutgoingCall(session)
        }
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidSetMuted muted: Bool, for uuid: UUID) {
        lock.lock()
        guard var session = sessionsByUUID[uuid] else {
            lock.unlock()
            return
        }
        session.isMuted = muted
        sessionsByUUID[uuid] = session
        notifySessionLocked()
        lock.unlock()
        delegate?.callUIManagerDidToggleMute(muted, for: session)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidPlayDTMF digits: String, for uuid: UUID) {
        lock.lock()
        let session = sessionsByUUID[uuid]
        lock.unlock()
        if let session {
            delegate?.callUIManagerDidSendDTMF(digits, for: session)
        }
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, didActivateAudioSession audioSession: AVAudioSession) {}
    public func callUIAdapter(_ adapter: any CallUIAdapter, didDeactivateAudioSession audioSession: AVAudioSession) {}

    private func notifySessionLocked() {
        let current = sessionsByUUID.values.first
        let cb = onSessionUpdated
        DispatchQueue.main.async {
            cb?(current)
        }
    }

    public static func deterministicUUID(for callID: String) -> UUID {
        if let parsed = UUID(uuidString: callID) {
            return parsed
        }
        let digest = Array(SHA256.hash(data: Data(callID.utf8)).prefix(16))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5],
            (digest[6] & 0x0F) | 0x40,
            (digest[7] & 0x3F) | 0x80,
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }
}
