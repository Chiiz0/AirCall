import AVFAudio
import CallKit
import Foundation
import UIKit

public final class CallKitAdapter: NSObject, CallUIAdapter, CXProviderDelegate, @unchecked Sendable {
    public let backendName: String = "CallKit"
    public let wireModeIdentifier: String = "callkit"
    public weak var eventsDelegate: (any CallUIEventsDelegate)?

    private let provider: CXProvider
    private let callController = CXCallController()

    public override init() {
        let config = CXProviderConfiguration()
        config.iconTemplateImageData = UIImage(resource: .callIcon).pngData()
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.phoneNumber, .generic]
        config.includesCallsInRecents = true

        self.provider = CXProvider(configuration: config)
        super.init()
        self.provider.setDelegate(self, queue: .main)
    }

    static func alreadyReported(_ error: any Error) -> Bool {
        (error as? CXErrorCodeIncomingCallError)?.code == .callUUIDAlreadyExists
    }

    public func reportIncomingCall(
        uuid: UUID,
        callerNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: callerNumber)
        update.localizedCallerName = displayName
        update.hasVideo = false
        update.supportsDTMF = true
        update.supportsHolding = true
        update.supportsGrouping = false
        update.supportsUngrouping = false

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            completion(error)
        }
    }

    public func startOutgoingCall(
        uuid: UUID,
        calleeNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let handle = CXHandle(type: .phoneNumber, value: calleeNumber)
        let startAction = CXStartCallAction(call: uuid, handle: handle)
        startAction.contactIdentifier = nil
        startAction.isVideo = false
        callController.request(CXTransaction(action: startAction)) { [weak self] err in
            if err == nil, let self {
                let update = CXCallUpdate()
                update.remoteHandle = CXHandle(type: .phoneNumber, value: calleeNumber)
                update.localizedCallerName = displayName
                update.supportsDTMF = true
                update.supportsHolding = true
                self.provider.reportCall(with: uuid, updated: update)
                self.provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
            }
            completion(err)
        }
    }

    public func updateDisplayName(uuid: UUID, number: String, displayName: String) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: number)
        update.localizedCallerName = displayName
        provider.reportCall(with: uuid, updated: update)
    }

    public func reportOutgoingCallConnecting(uuid: UUID) {
        provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
    }

    public func reportOutgoingCallConnected(uuid: UUID) {
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    public func reportRemoteCallEnded(uuid: UUID, isCancelledBeforeAnswer: Bool) {
        let reason: CXCallEndedReason = isCancelledBeforeAnswer ? .unanswered : .remoteEnded
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }

    public func requestLocalAnswerCall(uuid: UUID) {
        let answerAction = CXAnswerCallAction(call: uuid)
        callController.request(CXTransaction(action: answerAction)) { _ in }
    }

    public func requestLocalEndCall(uuid: UUID) {
        let endAction = CXEndCallAction(call: uuid)
        callController.request(CXTransaction(action: endAction)) { _ in }
    }

    public func requestSetMuted(uuid: UUID, muted: Bool) {
        let muteAction = CXSetMutedCallAction(call: uuid, muted: muted)
        callController.request(CXTransaction(action: muteAction)) { _ in }
    }

    public func requestSetHeld(uuid: UUID, onHold: Bool) {
        let holdAction = CXSetHeldCallAction(call: uuid, onHold: onHold)
        callController.request(CXTransaction(action: holdAction)) { _ in }
    }

    public func invalidate() {
        provider.invalidate()
    }

    // MARK: - CXProviderDelegate

    public func providerDidReset(_ provider: CXProvider) {
        eventsDelegate?.callUIAdapterDidReset(self)
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        let update = CXCallUpdate()
        update.remoteHandle = action.handle
        update.supportsDTMF = true
        update.supportsHolding = true
        provider.reportCall(with: action.callUUID, updated: update)
        eventsDelegate?.callUIAdapter(self, userDidStartOutgoingCall: action.callUUID, handle: action.handle.value)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidAnswerCall: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidEndCall: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidSetMuted: action.isMuted, for: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidSetHeld: action.isOnHold, for: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidPlayDTMF: action.digits, for: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        eventsDelegate?.callUIAdapter(self, didActivateAudioSession: audioSession)
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        eventsDelegate?.callUIAdapter(self, didDeactivateAudioSession: audioSession)
    }
}
