import AVFAudio
import CallKit
import Foundation

public final class CallKitAdapter: NSObject, CallUIAdapter, CXProviderDelegate {
    public let backendName: String = "CallKit"
    public weak var eventsDelegate: (any CallUIEventsDelegate)?

    private let provider: CXProvider
    private let callController = CXCallController()

    public override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.phoneNumber, .generic]
        config.includesCallsInRecents = true

        self.provider = CXProvider(configuration: config)
        super.init()
        self.provider.setDelegate(self, queue: .main)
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
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            completion(error)
        }
    }

    public func startOutgoingCall(uuid: UUID, calleeNumber: String, displayName: String) {
        let handle = CXHandle(type: .phoneNumber, value: calleeNumber)
        let startAction = CXStartCallAction(call: uuid, handle: handle)
        startAction.contactIdentifier = displayName
        startAction.isVideo = false
        callController.request(CXTransaction(action: startAction)) { [weak self] err in
            if err == nil {
                self?.provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
            }
        }
    }

    public func reportOutgoingCallConnected(uuid: UUID) {
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    public func reportRemoteCallEnded(uuid: UUID, isCancelledBeforeAnswer: Bool) {
        let reason: CXCallEndedReason = isCancelledBeforeAnswer ? .unanswered : .remoteEnded
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }

    public func requestLocalEndCall(uuid: UUID) {
        let endAction = CXEndCallAction(call: uuid)
        callController.request(CXTransaction(action: endAction)) { _ in }
    }

    public func requestSetMuted(uuid: UUID, muted: Bool) {
        let muteAction = CXSetMutedCallAction(call: uuid, muted: muted)
        callController.request(CXTransaction(action: muteAction)) { _ in }
    }

    // MARK: - CXProviderDelegate

    public func providerDidReset(_ provider: CXProvider) {}

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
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

    public func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        eventsDelegate?.callUIAdapter(self, userDidPlayDTMF: action.digits, for: action.callUUID)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        ManualAudioSessionController.shared.handleSystemDidActivate(audioSession)
        eventsDelegate?.callUIAdapter(self, didActivateAudioSession: audioSession)
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        ManualAudioSessionController.shared.handleSystemDidDeactivate(audioSession)
        eventsDelegate?.callUIAdapter(self, didDeactivateAudioSession: audioSession)
    }
}
