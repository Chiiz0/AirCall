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
            LocalBridgeStore.shared.upsertInboundSMS(
                msgId: decrypted.msg_id,
                subId: decrypted.sub_id,
                slotIndex: decrypted.slot_index,
                simLabel: decrypted.sim_label,
                sender: decrypted.sender,
                body: decrypted.body,
                timestampMs: decrypted.timestamp_ms
            )
            mutable.badge = NSNumber(value: LocalBridgeStore.shared.unreadInboundCount())

            let simPrefix = decrypted.sim_label.isEmpty ? "SIM" : decrypted.sim_label
            let flashTag = decrypted.is_flash_sms ? " ⚡闪信" : ""
            mutable.title = "[\(simPrefix)\(flashTag)] \(decrypted.sender)"
            mutable.body = decrypted.body
            mutable.interruptionLevel = .timeSensitive

            var updatedInfo = userInfo
            updatedInfo["sender"] = decrypted.sender
            updatedInfo["sub_id"] = Int(decrypted.sub_id)
            updatedInfo["sim_label"] = decrypted.sim_label
            updatedInfo["msg_id"] = decrypted.msg_id

            if let otp = OtpExtractor.extract(from: decrypted.body) {
                mutable.subtitle = "验证码：\(otp)（下拉通知一键复制）"
                mutable.categoryIdentifier = "CELLBRIDGE_OTP_SMS"
                updatedInfo["extracted_otp"] = otp
            } else {
                mutable.categoryIdentifier = "CELLBRIDGE_PLAIN_SMS"
            }
            mutable.userInfo = updatedInfo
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
