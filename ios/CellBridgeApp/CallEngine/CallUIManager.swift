import AVFAudio
import CryptoKit
import Foundation

public struct ActiveCallSession: Equatable, Sendable {
    public let uuid: UUID
    public let callID: String
    public fileprivate(set) var remoteNumber: String
    public fileprivate(set) var remoteDisplayName: String?
    fileprivate(set) var remoteRegion: String? = nil
    fileprivate var line: CallLineIdentity
    public var simLabel: String { line.label ?? "" }
    public var subID: Int32 { line.subID ?? -1 }
    public var slotIndex: Int32? { line.slotIndex }
    public let isOutgoing: Bool
    public var pendingSDPOffer: String?
    public var state: CallStateWire
    public var isMuted: Bool
    public var isOnHold: Bool
    public var isSpeakerOn: Bool
    public let startedAt: Date
    public var connectedAt: Date?

    fileprivate var caller: CallerIdentity {
        CallerIdentity(number: remoteNumber, name: remoteDisplayName, region: remoteRegion)
    }
}

public protocol CallUIManagerDelegate: AnyObject {
    func callUIManagerDidAcceptIncomingCall(_ session: ActiveCallSession)
    func callUIManagerDidRejectOrHangupCall(_ session: ActiveCallSession, wasAnswered: Bool)
    func callUIManagerDidStartOutgoingCall(_ session: ActiveCallSession)
    func callUIManagerDidToggleMute(_ muted: Bool, for session: ActiveCallSession)
    func callUIManagerDidToggleHold(_ onHold: Bool, for session: ActiveCallSession)
    func callUIManagerDidSendDTMF(_ digits: String, for session: ActiveCallSession)
}

/// Central call UI coordinator abstracting `CallKit` and `LiveCommunicationKit`.
public final class CallUIManager: CallUIEventsDelegate, @unchecked Sendable {
    public weak var delegate: (any CallUIManagerDelegate)?

    private let lock = NSLock()
    private var preference: CallUIModePreference
    private var adapter: any CallUIAdapter
    private var sessionsByUUID: [UUID: ActiveCallSession] = [:]
    private var uuidByCallID: [String: UUID] = [:]
    private var dispatchedOutgoingCallIDs: Set<String> = []
    private var recentlyEndedCallIDs: [String: Date] = [:]

    public var onSessionUpdated: (@Sendable (ActiveCallSession?) -> Void)?
    public var onCallEndedLog: (@Sendable (CallLogEntryWire) -> Void)?
    public var defaultOutgoingSimProvider: (@Sendable () -> (subID: Int32, slotIndex: Int32?, simLabel: String)?)?

    public init(preference: CallUIModePreference = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto) {
        PhoneRegion.prewarm()
        self.preference = preference
        if preference.resolvedBackendIsLiveCommunicationKit() {
            self.adapter = LiveCommunicationKitAdapter()
        } else {
            self.adapter = CallKitAdapter()
        }
        self.adapter.eventsDelegate = self
        ManualAudioSessionController.shared.onSpeakerStateChanged = { [weak self] speakerActive in
            guard let self else { return }
            self.lock.lock()
            if var first = self.sessionsByUUID.values.first, first.isSpeakerOn != speakerActive {
                first.isSpeakerOn = speakerActive
                self.sessionsByUUID[first.uuid] = first
                self.notifySessionLocked()
            }
            self.lock.unlock()
        }
    }

    public var activeBackendName: String {
        lock.lock()
        defer { lock.unlock() }
        return adapter.backendName
    }

    public var hasActiveCall: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !sessionsByUUID.isEmpty
    }

    public func hasOutgoingCall(_ callID: String) -> Bool {
        session(for: callID)?.isOutgoing == true
    }

    func session(for callID: String) -> ActiveCallSession? {
        lock.withLock {
            guard let uuid = uuidByCallID[callID] else { return nil }
            return sessionsByUUID[uuid]
        }
    }

    public var wireModeIdentifier: String {
        lock.lock()
        defer { lock.unlock() }
        return adapter.wireModeIdentifier
    }

    public func updateModePreference(_ preference: CallUIModePreference) {
        SharedKeychain.callUIModeRaw = preference.rawValue
        lock.lock()
        self.preference = preference
        let oldAdapter = self.adapter
        oldAdapter.eventsDelegate = nil
        let nextAdapter: any CallUIAdapter = preference.resolvedBackendIsLiveCommunicationKit()
            ? LiveCommunicationKitAdapter()
            : CallKitAdapter()
        nextAdapter.eventsDelegate = self
        self.adapter = nextAdapter
        lock.unlock()
        oldAdapter.invalidate()
    }

    /// A second delivery can supply the actual caller while the first system
    /// report is pending. Use the live session, including for late lookups.
    private func refreshCaller(for reported: ActiveCallSession, on target: any CallUIAdapter, reassert: Bool = false) {
        let uuid = reported.uuid
        guard let session = lock.withLock({ adapter === target ? sessionsByUUID[uuid] : nil }),
              session.callID == reported.callID else { return }
        let number = session.remoteNumber
        if reassert || session.caller != reported.caller {
            target.updateDisplayName(uuid: uuid, number: number, displayName: session.caller.systemDisplayName)
        }
        guard session.remoteRegion == nil else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let region = PhoneRegion.label(for: number) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let title = self.lock.withLock({ () -> String? in
                    guard self.adapter === target, var current = self.sessionsByUUID[uuid],
                          current.callID == session.callID, current.remoteNumber == number,
                          current.remoteRegion == nil else { return nil }
                    current.remoteRegion = region
                    self.sessionsByUUID[uuid] = current
                    self.notifySessionLocked()
                    return current.caller.systemDisplayName
                }) else { return }
                target.updateDisplayName(uuid: uuid, number: number, displayName: title)
            }
        }
    }

    /// Synchronously initiates system incoming call reporting on the immediate PushKit runloop turn.
    /// Safely handles PushKit + WebSocket arrival races and already-cancelled PushKit wakeups without triggering `0xbaadca11`.
    public func reportIncomingCallSynchronously(
        callID: String,
        callerNumber: String,
        callerName: String?,
        simLabel: String?,
        subID: Int32?,
        slotIndex: Int32? = nil,
        sdpOffer: String?,
        isFromVoIPPush: Bool = false,
        completion: @escaping @Sendable () -> Void
    ) {
        let uuid = Self.deterministicUUID(for: callID)
        let line = CallLineIdentity(subID: subID, slotIndex: slotIndex, label: simLabel)
        let resolvedName = (callerName?.isEmpty == false)
            ? callerName
            : ContactResolver.shared.displayName(for: callerNumber)
        // Never touch disk or wait for prewarming on the PushKit runloop turn.
        let caller = CallerIdentity(number: callerNumber, name: resolvedName, region: PhoneRegion.labelIfReady(for: callerNumber))
        let displayTitle = caller.systemDisplayName

        lock.lock()
        pruneEndedLocked()

        // Case A: Call was already terminated before this signal arrived.
        if recentlyEndedCallIDs[callID] != nil {
            let currentAdapter = adapter
            lock.unlock()
            if isFromVoIPPush {
                // Iron Law: A VoIP push MUST report to CallKit/LCK on this turn, then immediately report ended!
                currentAdapter.reportIncomingCall(uuid: uuid, callerNumber: callerNumber, displayName: displayTitle) { _ in
                    currentAdapter.reportRemoteCallEnded(uuid: uuid, isCancelledBeforeAnswer: true)
                    completion()
                }
            } else {
                completion()
            }
            return
        }

        // Case B: Session already registered (e.g. WebSocket arrived milliseconds before PushKit while backgrounded).
        if let existingUUID = uuidByCallID[callID], var existing = sessionsByUUID[existingUUID] {
            let previous = existing
            let merged = existing.caller.merging(caller)
            if merged.number != previous.caller.number { existing.remoteNumber = callerNumber }
            existing.remoteDisplayName = merged.name
            existing.remoteRegion = merged.region
            existing.line = isFromVoIPPush ? existing.line.fillingMissing(from: line)
                                           : line.fillingMissing(from: existing.line)
            if let sdpOffer, !sdpOffer.isEmpty {
                existing.pendingSDPOffer = sdpOffer
            }
            if existing != previous {
                sessionsByUUID[existingUUID] = existing
                notifySessionLocked()
            }
            let currentAdapter = adapter
            lock.unlock()
            if isFromVoIPPush {
                // Invoke reportIncomingCall on the same UUID so iOS PushKit sees the call report on this runloop turn
                // (CallKit returns callUUIDAlreadyExists harmlessly if already active).
                let reported = existing
                currentAdapter.reportIncomingCall(uuid: existingUUID, callerNumber: reported.remoteNumber,
                                                  displayName: merged.systemDisplayName) { [weak self] _ in
                    completion()
                    self?.refreshCaller(for: reported, on: currentAdapter, reassert: true)
                }
            } else {
                completion()
                if previous.caller != merged { refreshCaller(for: previous, on: currentAdapter) }
            }
            return
        }

        let session = ActiveCallSession(
            uuid: uuid,
            callID: callID,
            remoteNumber: callerNumber,
            remoteDisplayName: caller.name,
            remoteRegion: caller.region,
            line: line,
            isOutgoing: false,
            pendingSDPOffer: sdpOffer,
            state: .iosRinging,
            isMuted: false,
            isOnHold: false,
            isSpeakerOn: false,
            startedAt: Date(),
            connectedAt: nil
        )
        sessionsByUUID[uuid] = session
        uuidByCallID[callID] = uuid
        let currentAdapter = adapter
        let currentPref = preference
        notifySessionLocked()
        lock.unlock()

        currentAdapter.reportIncomingCall(
            uuid: uuid,
            callerNumber: callerNumber,
            displayName: displayTitle
        ) { [weak self] error in
            // PushKit and WebSocket can race to register the same UUID. That
            // result must not retire a working provider or discard its title.
            if let error, currentAdapter is CallKitAdapter, CallKitAdapter.alreadyReported(error) {
                completion()
                self?.refreshCaller(for: session, on: currentAdapter, reassert: true)
                return
            }
            // Automatic China CH/A hardware fallback if CallKit is restricted despite non-CN locale
            if error != nil, let self, currentPref == .auto, currentAdapter is CallKitAdapter {
                self.lock.lock()
                guard self.adapter === currentAdapter, let latest = self.sessionsByUUID[uuid] else {
                    self.lock.unlock()
                    completion()
                    return
                }
                let old = self.adapter
                old.eventsDelegate = nil
                let lck = LiveCommunicationKitAdapter()
                lck.eventsDelegate = self
                self.adapter = lck
                self.lock.unlock()
                CallUIModePreference.markHardwareCallKitRestricted()
                old.invalidate()
                lck.reportIncomingCall(uuid: uuid, callerNumber: latest.remoteNumber, displayName: latest.caller.systemDisplayName) { [weak self] error in
                    completion()
                    if error == nil { self?.refreshCaller(for: latest, on: lck) }
                }
                return
            }
            completion()
            if error == nil { self?.refreshCaller(for: session, on: currentAdapter) }
        }
    }

    public func startOutgoingCall(calleeNumber: String, subID: Int32, simLabel: String,
                                  slotIndex: Int32? = nil) -> ActiveCallSession? {
        let callID = UUID().uuidString.lowercased()
        let uuid = Self.deterministicUUID(for: callID)
        let resolvedName = ContactResolver.shared.displayName(for: calleeNumber)
        let session = ActiveCallSession(
            uuid: uuid,
            callID: callID,
            remoteNumber: calleeNumber,
            remoteDisplayName: resolvedName,
            remoteRegion: PhoneRegion.label(for: calleeNumber),
            line: CallLineIdentity(subID: subID, slotIndex: slotIndex, label: simLabel),
            isOutgoing: true,
            pendingSDPOffer: nil,
            state: .dialing,
            isMuted: false,
            isOnHold: false,
            isSpeakerOn: false,
            startedAt: Date(),
            connectedAt: nil
        )

        lock.lock()
        // Keep the current PeerConnection intact across double taps and system redial.
        guard sessionsByUUID.isEmpty else {
            lock.unlock()
            return nil
        }
        sessionsByUUID[uuid] = session
        uuidByCallID[callID] = uuid
        let currentAdapter = adapter
        let currentPref = preference
        notifySessionLocked()
        lock.unlock()

        let displayTitle = session.caller.systemDisplayName
        currentAdapter.startOutgoingCall(
            uuid: uuid,
            calleeNumber: calleeNumber,
            displayName: displayTitle
        ) { [weak self] error in
            guard let self, error != nil else { return }
            if currentPref == .auto, currentAdapter is CallKitAdapter {
                // Automatic China CH/A hardware fallback on outgoing calls when CallKit rejects CXStartCallAction!
                self.lock.lock()
                guard self.adapter === currentAdapter, self.sessionsByUUID[uuid] != nil,
                      !self.dispatchedOutgoingCallIDs.contains(callID) else {
                    self.lock.unlock()
                    return
                }
                currentAdapter.eventsDelegate = nil
                let lck = LiveCommunicationKitAdapter()
                lck.eventsDelegate = self
                self.adapter = lck
                self.lock.unlock()
                CallUIModePreference.markHardwareCallKitRestricted()
                currentAdapter.invalidate()
                lck.startOutgoingCall(uuid: uuid, calleeNumber: calleeNumber, displayName: displayTitle) { [weak self] lckErr in
                    if lckErr != nil {
                        self?.failOutgoingStart(uuid: uuid)
                    }
                }
            } else {
                self.failOutgoingStart(uuid: uuid)
            }
        }
        return session
    }

    // A rejected system start cannot activate manual WebRTC audio. No call has been
    // registered with the provider or the gateway, so only the local session needs ending.
    private func failOutgoingStart(uuid: UUID) {
        lock.lock()
        guard let session = sessionsByUUID[uuid], session.isOutgoing,
              !dispatchedOutgoingCallIDs.contains(session.callID) else {
            lock.unlock()
            return
        }
        sessionsByUUID.removeValue(forKey: uuid)
        uuidByCallID.removeValue(forKey: session.callID)
        recentlyEndedCallIDs[session.callID] = Date()
        notifySessionLocked()
        lock.unlock()
        NSLog("AirCallAudio systemStart=failed")
        emitCallEndedLog(session: session, reason: .mediaFailure)
    }

    public func handleRemoteCallStateChanged(callID: String, state: CallStateWire, subID: Int32? = nil,
                                             slotIndex: Int32? = nil, simLabel: String? = nil) {
        lock.lock()
        guard let uuid = uuidByCallID[callID], var session = sessionsByUUID[uuid] else {
            lock.unlock()
            return
        }
        let line = CallLineIdentity(subID: subID, slotIndex: slotIndex, label: simLabel)
        session.line = line.fillingMissing(from: session.line)
        session.state = state
        session.isOnHold = (state == .holding)
        let becameActive = ((state == .active || state == .holding) && session.connectedAt == nil)
        if becameActive {
            session.connectedAt = Date()
        }
        sessionsByUUID[uuid] = session
        let currentAdapter = adapter
        let isOut = session.isOutgoing
        notifySessionLocked()
        lock.unlock()

        if isOut {
            if state == .alerting {
                currentAdapter.reportOutgoingCallConnecting(uuid: uuid)
            } else if becameActive {
                currentAdapter.reportOutgoingCallConnected(uuid: uuid)
            }
        }
    }

    /// Terminates ringing or active call when remote caller cancels (`REMOTE_CANCEL`) or hangs up.
    public func handleRemoteHangup(callID: String, reason: HangupReasonWire) {
        lock.lock()
        pruneEndedLocked()
        recentlyEndedCallIDs[callID] = Date()
        let targetUUID = uuidByCallID[callID] ?? Self.deterministicUUID(for: callID)
        let removed = sessionsByUUID.removeValue(forKey: targetUUID)
        uuidByCallID.removeValue(forKey: callID)
        dispatchedOutgoingCallIDs.remove(callID)
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        let cancelledEarly = (reason == .remoteCancel || reason == .parkingTimeout || removed?.connectedAt == nil)
        currentAdapter.reportRemoteCallEnded(uuid: targetUUID, isCancelledBeforeAnswer: cancelledEarly)
        if let removed {
            emitCallEndedLog(session: removed, reason: reason)
        }
    }

    /// Synchronizes hold state changed on the remote gateway/server without echoing `call.hold` back.
    public func handleRemoteCallHold(callID: String, onHold: Bool) {
        lock.lock()
        guard let uuid = uuidByCallID[callID], var session = sessionsByUUID[uuid] else {
            lock.unlock()
            return
        }
        guard session.isOnHold != onHold else {
            lock.unlock()
            return
        }
        session.isOnHold = onHold
        session.state = onHold ? .holding : .active
        sessionsByUUID[uuid] = session
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        currentAdapter.requestSetHeld(uuid: uuid, onHold: onHold)
    }

    public func answerActiveCallLocally() {
        lock.lock()
        guard let first = sessionsByUUID.values.first, !first.isOutgoing, first.connectedAt == nil else {
            lock.unlock()
            return
        }
        let currentAdapter = adapter
        lock.unlock()
        currentAdapter.requestLocalAnswerCall(uuid: first.uuid)
    }

    public func hangupActiveCallLocally() {
        lock.lock()
        guard let session = sessionsByUUID.values.first else {
            lock.unlock()
            return
        }
        // Remove session and dismiss in-app overlay immediately (0ms) so hangup NEVER deadlocks
        // even if CallKit / LiveCommunicationKit rejected StartAction or EndAction!
        sessionsByUUID.removeValue(forKey: session.uuid)
        uuidByCallID.removeValue(forKey: session.callID)
        dispatchedOutgoingCallIDs.remove(session.callID)
        recentlyEndedCallIDs[session.callID] = Date()
        let wasAnswered = (session.connectedAt != nil)
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()

        currentAdapter.requestLocalEndCall(uuid: session.uuid)
        let localReason: HangupReasonWire = (wasAnswered || session.isOutgoing) ? .iosHangup : .iosRejected
        emitCallEndedLog(session: session, reason: localReason)
        delegate?.callUIManagerDidRejectOrHangupCall(session, wasAnswered: wasAnswered)
    }

    public func setMutedLocally(_ muted: Bool) {
        lock.lock()
        guard var first = sessionsByUUID.values.first else {
            lock.unlock()
            return
        }
        guard first.isMuted != muted else {
            lock.unlock()
            return
        }
        first.isMuted = muted
        sessionsByUUID[first.uuid] = first
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()
        currentAdapter.requestSetMuted(uuid: first.uuid, muted: muted)
        delegate?.callUIManagerDidToggleMute(muted, for: first)
    }

    public func setOnHoldLocally(_ onHold: Bool) {
        lock.lock()
        guard var first = sessionsByUUID.values.first, first.connectedAt != nil else {
            lock.unlock()
            return
        }
        guard first.isOnHold != onHold else {
            lock.unlock()
            return
        }
        first.isOnHold = onHold
        first.state = onHold ? .holding : .active
        sessionsByUUID[first.uuid] = first
        let currentAdapter = adapter
        notifySessionLocked()
        lock.unlock()
        currentAdapter.requestSetHeld(uuid: first.uuid, onHold: onHold)
        delegate?.callUIManagerDidToggleHold(onHold, for: first)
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
        dispatchedOutgoingCallIDs.remove(session.callID)
        recentlyEndedCallIDs[session.callID] = Date()
        let wasAnswered = (session.connectedAt != nil)
        notifySessionLocked()
        lock.unlock()
        let localReason: HangupReasonWire = (wasAnswered || session.isOutgoing) ? .iosHangup : .iosRejected
        emitCallEndedLog(session: session, reason: localReason)
        delegate?.callUIManagerDidRejectOrHangupCall(session, wasAnswered: wasAnswered)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidStartOutgoingCall uuid: UUID, handle: String) {
        let cleaned = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        pruneEndedLocked()
        // A delayed Start after cancellation must not be mistaken for a fresh system redial.
        guard adapter === self.adapter, recentlyEndedCallIDs[uuid.uuidString.lowercased()] == nil else {
            lock.unlock()
            return
        }
        var session = sessionsByUUID[uuid]
        let isSystemRedial = session == nil
        if session == nil && !cleaned.isEmpty {
            // Externally initiated redials must have a real subscription.
            guard sessionsByUUID.isEmpty, let simFallback = defaultOutgoingSimProvider?() else {
                lock.unlock()
                adapter.reportRemoteCallEnded(uuid: uuid, isCancelledBeforeAnswer: true)
                return
            }
            let callID = uuid.uuidString.lowercased()
            let resolvedName = ContactResolver.shared.displayName(for: cleaned)
            let synthesized = ActiveCallSession(
                uuid: uuid,
                callID: callID,
                remoteNumber: cleaned,
                remoteDisplayName: resolvedName,
                line: CallLineIdentity(subID: simFallback.subID, slotIndex: simFallback.slotIndex,
                                       label: simFallback.simLabel),
                isOutgoing: true,
                pendingSDPOffer: nil,
                state: .dialing,
                isMuted: false,
                isOnHold: false,
                isSpeakerOn: false,
                startedAt: Date(),
                connectedAt: nil
            )
            sessionsByUUID[uuid] = synthesized
            uuidByCallID[callID] = uuid
            session = synthesized
            notifySessionLocked()
        }
        var shouldDispatch = false
        if let s = session, !dispatchedOutgoingCallIDs.contains(s.callID) {
            dispatchedOutgoingCallIDs.insert(s.callID)
            shouldDispatch = true
        }
        lock.unlock()
        if let session, shouldDispatch {
            delegate?.callUIManagerDidStartOutgoingCall(session)
            if isSystemRedial { refreshCaller(for: session, on: adapter) }
        }
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidSetMuted muted: Bool, for uuid: UUID) {
        lock.lock()
        guard var session = sessionsByUUID[uuid], session.isMuted != muted else {
            lock.unlock()
            return
        }
        session.isMuted = muted
        sessionsByUUID[uuid] = session
        notifySessionLocked()
        lock.unlock()
        delegate?.callUIManagerDidToggleMute(muted, for: session)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidSetHeld onHold: Bool, for uuid: UUID) {
        lock.lock()
        guard var session = sessionsByUUID[uuid], session.isOnHold != onHold else {
            lock.unlock()
            return
        }
        session.isOnHold = onHold
        session.state = onHold ? .holding : .active
        sessionsByUUID[uuid] = session
        notifySessionLocked()
        lock.unlock()
        delegate?.callUIManagerDidToggleHold(onHold, for: session)
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, userDidPlayDTMF digits: String, for uuid: UUID) {
        lock.lock()
        let session = sessionsByUUID[uuid]
        lock.unlock()
        if let session {
            delegate?.callUIManagerDidSendDTMF(digits, for: session)
        }
    }

    public func callUIAdapter(_ adapter: any CallUIAdapter, didActivateAudioSession audioSession: AVAudioSession) {
        guard lock.withLock({ adapter === self.adapter }) else { return }
        ManualAudioSessionController.shared.handleSystemDidActivate(audioSession)
    }
    public func callUIAdapter(_ adapter: any CallUIAdapter, didDeactivateAudioSession audioSession: AVAudioSession) {
        guard lock.withLock({ adapter === self.adapter }) else { return }
        ManualAudioSessionController.shared.handleSystemDidDeactivate(audioSession)
    }

    public func callUIAdapterDidReset(_ adapter: any CallUIAdapter) {
        lock.lock()
        // Ignore late `providerDidReset` callbacks from a retired adapter after CallKit -> LCK fallback!
        guard adapter === self.adapter else {
            lock.unlock()
            return
        }
        let orphaned = Array(sessionsByUUID.values)
        for s in orphaned {
            recentlyEndedCallIDs[s.callID] = Date()
        }
        sessionsByUUID.removeAll()
        uuidByCallID.removeAll()
        dispatchedOutgoingCallIDs.removeAll()
        notifySessionLocked()
        lock.unlock()

        ManualAudioSessionController.shared.handleProviderDidReset()
        for s in orphaned {
            let wasAnswered = (s.connectedAt != nil)
            emitCallEndedLog(session: s, reason: .mediaFailure)
            delegate?.callUIManagerDidRejectOrHangupCall(s, wasAnswered: wasAnswered)
        }
    }

    private func pruneEndedLocked() {
        let cutoff = Date().addingTimeInterval(-90)
        recentlyEndedCallIDs = recentlyEndedCallIDs.filter { $0.value > cutoff }
    }

    private func notifySessionLocked() {
        let current = sessionsByUUID.values.first
        let cb = onSessionUpdated
        DispatchQueue.main.async {
            cb?(current)
        }
    }

    private func emitCallEndedLog(session: ActiveCallSession, reason: HangupReasonWire) {
        let entry = CallLogEntryWire(
            endedCallID: session.callID, isOutgoing: session.isOutgoing, line: session.line,
            remoteNumber: session.remoteNumber, reason: reason, startedAt: session.startedAt,
            connectedAt: session.connectedAt, endedAt: Date()
        )
        let cb = onCallEndedLog
        DispatchQueue.main.async {
            cb?(entry)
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
