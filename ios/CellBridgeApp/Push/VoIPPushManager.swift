import Foundation
import PushKit

/// Handles PushKit `.voIP` incoming call wakeups strictly obeying Apple's single-runloop synchronous report rule.
public final class VoIPPushManager: NSObject, PKPushRegistryDelegate, @unchecked Sendable {

    private let pushRegistry: PKPushRegistry
    private let callUIManager: CallUIManager

    public var onVoIPTokenUpdated: (@Sendable (String) -> Void)?
    public var onWakeupFromVoIPPush: (@Sendable (_ callID: String, _ sdpOffer: String?) -> Void)?

    public init(callUIManager: CallUIManager) {
        self.callUIManager = callUIManager
        self.pushRegistry = PKPushRegistry(queue: .main)
        super.init()
        self.pushRegistry.delegate = self
        self.pushRegistry.desiredPushTypes = [.voIP]
    }

    public func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate pushCredentials: PKPushCredentials,
        for type: PKPushType
    ) {
        guard type == .voIP else { return }
        let hexToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        onVoIPTokenUpdated?(hexToken)
    }

    public func pushRegistry(
        _ registry: PKPushRegistry,
        didInvalidatePushTokenFor type: PKPushType
    ) {
        guard type == .voIP else { return }
        onVoIPTokenUpdated?("")
    }

    /// Iron Law: Unconditionally report incoming call to CallKit / LiveCommunicationKit
    /// on the immediate turn before firing `completion()`.
    public func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        guard type == .voIP else {
            completion()
            return
        }

        let dict = payload.dictionaryPayload
        let voipDict = dict["cellbridge_voip"] as? [String: Any]

        let callID = (voipDict?["call_id"] as? String)
            ?? (dict["call_id"] as? String)
            ?? UUID().uuidString.lowercased()
        let callerNumber = (voipDict?["caller_number"] as? String)
            ?? (dict["caller_number"] as? String)
            ?? "未知号码"
        let callerName = voipDict?["caller_name"] as? String
        let simLabel = (voipDict?["sim_label"] as? String) ?? "SIM1"
        let subID = Int32((voipDict?["sub_id"] as? Int) ?? 1)
        let sdpOffer = voipDict?["sdp_offer"] as? String

        nonisolated(unsafe) let rawCompletion = completion
        let sendableCompletion: @Sendable () -> Void = {
            DispatchQueue.main.async {
                rawCompletion()
            }
        }

        // 1. Report incoming call unconditionally before completion()
        callUIManager.reportIncomingCallSynchronously(
            callID: callID,
            callerNumber: callerNumber,
            callerName: callerName,
            simLabel: simLabel,
            subID: subID,
            sdpOffer: sdpOffer,
            completion: sendableCompletion
        )

        // 2. Wake WebSocket signaling in parallel to sync active/cancelled state and pre-negotiate WebRTC
        onWakeupFromVoIPPush?(callID, sdpOffer)
    }
}
