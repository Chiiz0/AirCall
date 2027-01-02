import AVFAudio
import Foundation
import LiveCommunicationKit
import UIKit

/// Native iOS 17.4+ `LiveCommunicationKit` (`ConversationManager`) adapter designed specifically
/// for China Mainland (`CH/A`) iPhones, supporting PushKit wake, Dynamic Island, and lockscreen banners.
public final class LiveCommunicationKitAdapter: NSObject, CallUIAdapter, ConversationManagerDelegate, @unchecked Sendable {
    public let backendName: String = "LiveCommunicationKit"
    public let wireModeIdentifier: String = "live_communication_kit"
    public weak var eventsDelegate: (any CallUIEventsDelegate)?

    private let manager: ConversationManager
    private let stateLock = NSLock()
    /// Tracks calls cancelled remotely before `reportNewIncomingConversation` XPC await completes.
    private var pendingEndByUUID: [UUID: Bool] = [:]

    public override init() {
        let config = ConversationManager.Configuration(
            ringtoneName: nil,
            iconTemplateImageData: UIImage(resource: .callIcon).pngData(),
            maximumConversationGroups: 1,
            maximumConversationsPerConversationGroup: 1,
            includesConversationInRecents: true,
            supportsVideo: false,
            supportedHandleTypes: [.phoneNumber, .generic]
        )
        self.manager = ConversationManager(configuration: config)
        super.init()
        self.manager.delegate = self
    }

    public func reportIncomingCall(
        uuid: UUID,
        callerNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let remoteHandle = Handle(type: .phoneNumber, value: callerNumber, displayName: displayName)
        let update = Conversation.Update(
            localMember: nil,
            members: [remoteHandle],
            activeRemoteMembers: [remoteHandle],
            capabilities: [.playingTones, .pausing]
        )

        Task { @MainActor in
            do {
                try await manager.reportNewIncomingConversation(uuid: uuid, update: update)
                let earlyCancel = takePendingEnd(for: uuid)
                if let earlyCancel, let conv = manager.conversations.first(where: { $0.uuid == uuid }) {
                    let reason: Conversation.EndedReason = earlyCancel ? .unanswered : .remoteEnded
                    manager.reportConversationEvent(.conversationEnded(Date(), reason), for: conv)
                }
                completion(nil)
            } catch {
                _ = takePendingEnd(for: uuid)
                completion(error)
            }
        }
    }

    private func takePendingEnd(for uuid: UUID) -> Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingEndByUUID.removeValue(forKey: uuid)
    }

    public func startOutgoingCall(
        uuid: UUID,
        calleeNumber: String,
        displayName: String,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let handle = Handle(type: .phoneNumber, value: calleeNumber, displayName: displayName)
        let action = StartConversationAction(conversationUUID: uuid, handles: [handle], isVideo: false)
        Task { @MainActor in
            do {
                try await manager.perform([action])
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    public func updateDisplayName(uuid: UUID, number: String, displayName: String) {
        performOnMain { [weak self] in
            guard let self, let conv = self.manager.conversations.first(where: { $0.uuid == uuid }) else { return }
            let remote = Handle(type: .phoneNumber, value: number, displayName: displayName)
            let update = Conversation.Update(members: [remote], activeRemoteMembers: [remote])
            self.manager.reportConversationEvent(.conversationUpdated(update), for: conv)
        }
    }

    public func reportOutgoingCallConnecting(uuid: UUID) {
        performOnMain { [weak self] in
            guard let self, let conv = self.manager.conversations.first(where: { $0.uuid == uuid }) else { return }
            self.manager.reportConversationEvent(.conversationStartedConnecting(Date()), for: conv)
        }
    }

    public func reportOutgoingCallConnected(uuid: UUID) {
        performOnMain { [weak self] in
            guard let self, let conv = self.manager.conversations.first(where: { $0.uuid == uuid }) else { return }
            self.manager.reportConversationEvent(.conversationConnected(Date()), for: conv)
        }
    }

    public func reportRemoteCallEnded(uuid: UUID, isCancelledBeforeAnswer: Bool) {
        performOnMain { [weak self] in
            guard let self else { return }
            if let conv = self.manager.conversations.first(where: { $0.uuid == uuid }) {
                self.stateLock.lock()
                self.pendingEndByUUID.removeValue(forKey: uuid)
                self.stateLock.unlock()
                let reason: Conversation.EndedReason = isCancelledBeforeAnswer ? .unanswered : .remoteEnded
                self.manager.reportConversationEvent(.conversationEnded(Date(), reason), for: conv)
            } else {
                // Buffer hangup in case `reportNewIncomingConversation` is still awaiting system XPC completion!
                self.stateLock.lock()
                self.pendingEndByUUID[uuid] = isCancelledBeforeAnswer
                self.stateLock.unlock()
            }
        }
    }

    private func performOnMain(_ block: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    public func requestLocalAnswerCall(uuid: UUID) {
        let action = JoinConversationAction(conversationUUID: uuid)
        Task {
            try? await manager.perform([action])
        }
    }

    public func requestLocalEndCall(uuid: UUID) {
        let action = EndConversationAction(conversationUUID: uuid)
        Task {
            try? await manager.perform([action])
        }
    }

    public func requestSetMuted(uuid: UUID, muted: Bool) {
        let action = MuteConversationAction(conversationUUID: uuid, isMuted: muted)
        Task {
            try? await manager.perform([action])
        }
    }

    public func requestSetHeld(uuid: UUID, onHold: Bool) {
        let action = PauseConversationAction(conversationUUID: uuid, isPaused: onHold)
        Task {
            try? await manager.perform([action])
        }
    }

    public func invalidate() {
        manager.invalidate()
    }

    // MARK: - ConversationManagerDelegate

    public func conversationManager(_ manager: ConversationManager, conversationChanged conversation: Conversation) {}
    public func conversationManagerDidBegin(_ manager: ConversationManager) {}
    public func conversationManagerDidReset(_ manager: ConversationManager) {
        stateLock.lock()
        pendingEndByUUID.removeAll()
        stateLock.unlock()
        eventsDelegate?.callUIAdapterDidReset(self)
    }

    public func conversationManager(_ manager: ConversationManager, perform action: ConversationAction) {
        switch action {
        case let start as StartConversationAction:
            let number = start.handles.first?.value ?? ""
            eventsDelegate?.callUIAdapter(self, userDidStartOutgoingCall: start.conversationUUID, handle: number)
            start.fulfill(dateStarted: Date())

        case let join as JoinConversationAction:
            eventsDelegate?.callUIAdapter(self, userDidAnswerCall: join.conversationUUID)
            join.fulfill(dateConnected: Date())

        case let end as EndConversationAction:
            eventsDelegate?.callUIAdapter(self, userDidEndCall: end.conversationUUID)
            end.fulfill(dateEnded: Date())

        case let mute as MuteConversationAction:
            eventsDelegate?.callUIAdapter(self, userDidSetMuted: mute.isMuted, for: mute.conversationUUID)
            mute.fulfill()

        case let pause as PauseConversationAction:
            eventsDelegate?.callUIAdapter(self, userDidSetHeld: pause.isPaused, for: pause.conversationUUID)
            pause.fulfill()

        case let tone as PlayToneAction:
            eventsDelegate?.callUIAdapter(self, userDidPlayDTMF: tone.digits, for: tone.conversationUUID)
            tone.fulfill()

        default:
            action.fulfill()
        }
    }

    public func conversationManager(_ manager: ConversationManager, timedOutPerforming action: ConversationAction) {
        action.fail()
    }

    public func conversationManager(_ manager: ConversationManager, didActivate audioSession: AVAudioSession) {
        eventsDelegate?.callUIAdapter(self, didActivateAudioSession: audioSession)
    }

    public func conversationManager(_ manager: ConversationManager, didDeactivate audioSession: AVAudioSession) {
        eventsDelegate?.callUIAdapter(self, didDeactivateAudioSession: audioSession)
    }
}
