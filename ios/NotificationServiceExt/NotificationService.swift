import Foundation
import UserNotifications

/// Notification Service Extension:
/// 1. Reads pre-shared 32-byte AES-256-GCM key from App Group Keychain.
/// 2. Decrypts `encrypted_sms` APNs payload locally on-device (Apple never sees plaintext OTP).
/// 3. Persists decrypted SMS directly into shared App Group SQLite (WAL) database.
/// 4. Extracts 4–8 digit OTP codes and rewrites notification subtitle + category for one-tap lockscreen copy & reply.
public final class NotificationService: UNNotificationServiceExtension {

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        guard let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) else {
            contentHandler(request.content)
            return
        }
        self.bestAttemptContent = mutable

        let userInfo = mutable.userInfo
        if let encryptedB64 = userInfo["encrypted_sms"] as? String,
           !encryptedB64.isEmpty,
           let keyData = SharedKeychain.loadSMSKeyData(),
           let decrypted = try? SmsCrypto.decrypt(combinedBase64: encryptedB64, keyData: keyData) {

            // Persist immediately to shared App Group SQLite DB
            let stored = LocalBridgeStore.shared.upsertInboundSMS(
                msgId: decrypted.msg_id,
                subId: decrypted.sub_id,
                slotIndex: decrypted.slot_index,
                simLabel: decrypted.sim_label,
                sender: decrypted.sender,
                body: decrypted.body,
                timestampMs: decrypted.timestamp_ms
            )

            let simPrefix = decrypted.sim_label.isEmpty ? "SIM" : decrypted.sim_label
            let flashTag = decrypted.is_flash_sms ? " ⚡闪信" : ""
            mutable.title = "[\(simPrefix)\(flashTag)] \(decrypted.sender)"
            mutable.body = decrypted.body

            var updatedInfo = userInfo
            updatedInfo["sender"] = decrypted.sender
            updatedInfo["sub_id"] = Int(decrypted.sub_id)
            updatedInfo["sim_label"] = decrypted.sim_label
            updatedInfo["msg_id"] = decrypted.msg_id

            let region = PhoneRegion.label(for: decrypted.sender)
            if let otp = OtpExtractor.extract(from: decrypted.body) {
                mutable.subtitle = region.map { "验证码：\(otp) · \($0)" } ?? "验证码：\(otp)（下拉通知一键复制）"
                mutable.categoryIdentifier = SMSNotification.otp
                updatedInfo["extracted_otp"] = otp
            } else {
                if let region { mutable.subtitle = region }
                mutable.categoryIdentifier = SMSNotification.plain
            }
            mutable.userInfo = updatedInfo

            // Reconcile as close to delivery as possible. The app may have
            // already read or deleted the WebSocket copy of this message.
            let state = stored ? LocalBridgeStore.shared.inboundState(decrypted.msg_id) : .unavailable
            if state == .read || state == .deleted {
                mutable.interruptionLevel = .passive
                mutable.sound = nil
                if state == .deleted {
                    mutable.title = "短信已删除"
                    mutable.body = ""
                    mutable.subtitle = ""
                    mutable.categoryIdentifier = SMSNotification.deleted
                    mutable.userInfo = ["msg_id": decrypted.msg_id]
                }
            } else {
                mutable.interruptionLevel = .timeSensitive
            }
            if stored {
                mutable.badge = LocalBridgeStore.shared.unreadInboundCountIfAvailable().map { NSNumber(value: $0) }
            }
        } else if let encryptedAlertB64 = userInfo["encrypted_alert"] as? String,
                  !encryptedAlertB64.isEmpty,
                  let keyData = SharedKeychain.loadSMSKeyData(),
                  let decAlert = try? SmsCrypto.decryptAlert(combinedBase64: encryptedAlertB64, keyData: keyData) {
            mutable.title = decAlert.title
            mutable.body = decAlert.body
            mutable.interruptionLevel = .timeSensitive
            mutable.categoryIdentifier = ""
        } else {
            // Avoid showing broken Copy OTP / Quick Reply actions if AES key is not yet configured
            mutable.categoryIdentifier = ""
        }

        contentHandler(mutable)
    }

    public override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }
}
