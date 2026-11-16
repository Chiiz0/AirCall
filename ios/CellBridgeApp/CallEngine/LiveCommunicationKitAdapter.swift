import AVFAudio
import Foundation
import LiveCommunicationKit

/// Native iOS 17.4+ `LiveCommunicationKit` (`ConversationManager`) adapter designed specifically
/// for China Mainland (`CH/A`) iPhones, supporting PushKit wake, Dynamic Island, and lockscreen banners.
public final class LiveCommunicationKitAdapter: NSObject, CallUIAdapter, ConversationManagerDelegate, @unchecked Sendable {
    public let backendName: String = "LiveCommunicationKit"
    public weak var eventsDelegate: (any CallUIEventsDelegate)?

    private let manager: ConversationManager

    public override init() {
        let config = ConversationManager.Configuration(
            ringtoneName: nil,
            iconTemplateImageData: nil,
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
            capabilities: [.playingTones]
        )

        Task { @MainActor in
            do {
                try await manager.reportNewIncomingConversation(uuid: uuid, update: update)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    public func startOutgoingCall(uuid: UUID, calleeNumber: String, displayName: String) {
        let handle = Handle(type: .phoneNumber, value: calleeNumber, displayName: displayName)
        let action = StartConversationAction(conversationUUID: uuid, handles: [handle], isVideo: false)
        Task {
            try? await manager.perform([action])
        }
    }

    public func reportOutgoingCallConnected(uuid: UUID) {
        guard let conv = manager.conversations.first(where: { $0.uuid == uuid }) else { return }
        manager.reportConversationEvent(.conversationConnected(Date()), for: conv)
    }

    public func reportRemoteCallEnded(uuid: UUID, isCancelledBeforeAnswer: Bool) {
        guard let conv = manager.conversations.first(where: { $0.uuid == uuid }) else { return }
        let reason: Conversation.EndedReason = isCancelledBeforeAnswer ? .unanswered : .remoteEnded
        manager.reportConversationEvent(.conversationEnded(Date(), reason), for: conv)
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

    // MARK: - ConversationManagerDelegate

    public func conversationManager(_ manager: ConversationManager, conversationChanged conversation: Conversation) {}
    public func conversationManagerDidBegin(_ manager: ConversationManager) {}
    public func conversationManagerDidReset(_ manager: ConversationManager) {}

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
        ManualAudioSessionController.shared.handleSystemDidActivate(audioSession)
        eventsDelegate?.callUIAdapter(self, didActivateAudioSession: audioSession)
    }

    public func conversationManager(_ manager: ConversationManager, didDeactivate audioSession: AVAudioSession) {
        ManualAudioSessionController.shared.handleSystemDidDeactivate(audioSession)
        eventsDelegate?.callUIAdapter(self, didDeactivateAudioSession: audioSession)
    }
}
