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

        // Prefer end-to-end AES-256-GCM encrypted VoIP payload (`encrypted_voip`, used by Official App Store Push Relay
        // and E2EE direct mode); fall back seamlessly to `cellbridge_voip` or placeholder while honoring synchronous report!
        let decryptedVoIP: DecryptedVoIPPayload? = {
            guard let encB64 = dict["encrypted_voip"] as? String,
                  !encB64.isEmpty,
                  let keyData = SharedKeychain.loadSMSKeyData() else {
                return nil
            }
            return try? SmsCrypto.decryptVoIP(combinedBase64: encB64, keyData: keyData)
        }()

        let callID = decryptedVoIP?.call_id
            ?? (voipDict?["call_id"] as? String)
            ?? (dict["call_id"] as? String)
            ?? UUID().uuidString.lowercased()
        let callerNumber = decryptedVoIP?.caller_number
            ?? (voipDict?["caller_number"] as? String)
            ?? (dict["caller_number"] as? String)
            ?? ((dict["encrypted_voip"] != nil) ? "加密来电" : "未知号码")
        let callerName = decryptedVoIP?.caller_name ?? (voipDict?["caller_name"] as? String)
        let simLabel = decryptedVoIP?.sim_label ?? (voipDict?["sim_label"] as? String)
        let subID = decryptedVoIP?.sub_id ?? (voipDict?["sub_id"] as? NSNumber)?.int32Value
        let slotIndex = decryptedVoIP?.slot_index ?? (voipDict?["slot_index"] as? NSNumber)?.int32Value
        let sdpOffer = decryptedVoIP?.sdp_offer ?? (voipDict?["sdp_offer"] as? String)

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
            slotIndex: slotIndex,
            sdpOffer: sdpOffer,
            isFromVoIPPush: true,
            completion: sendableCompletion
        )

        // 2. Wake WebSocket signaling in parallel to sync active/cancelled state and pre-negotiate WebRTC
        onWakeupFromVoIPPush?(callID, sdpOffer)
    }
}
