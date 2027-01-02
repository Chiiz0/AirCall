import Foundation
import CryptoKit
import Contacts
import Intents
import UIKit
import UserNotifications

/// The system can expire the extension while Contacts or SiriKit is still replying.
/// Publish complete snapshots only, with exactly one consumer of the completion.
private final class Delivery: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent

    init(_ content: UNNotificationContent, _ handler: @escaping (UNNotificationContent) -> Void) {
        self.fallback = content
        self.handler = handler
    }

    func save(_ content: UNNotificationContent) {
        lock.withLock { fallback = content }
    }

    func finish(_ result: UNNotificationContent? = nil) {
        let (callback, snapshot) = lock.withLock {
            defer { handler = nil }
            return (handler, result ?? fallback)
        }
        callback?(snapshot)
    }
}

public final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var delivery: Delivery?

    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let delivery = Delivery(request.content, contentHandler)
        lock.withLock { self.delivery = delivery }
        guard let mutable = request.content.mutableCopy() as? UNMutableNotificationContent else {
            delivery.finish()
            return
        }
        let info = request.content.userInfo
        if let encrypted = info["encrypted_sms"] as? String,
           let key = SharedKeychain.loadSMSKeyData(),
           let sms = try? SmsCrypto.decrypt(combinedBase64: encrypted, keyData: key) {
            present(sms, content: mutable, delivery: delivery)
            return
        }
        if let encrypted = info["encrypted_alert"] as? String,
           let key = SharedKeychain.loadSMSKeyData(),
           let alert = try? SmsCrypto.decryptAlert(combinedBase64: encrypted, keyData: key) {
            mutable.title = alert.title
            mutable.body = alert.body
            mutable.interruptionLevel = .timeSensitive
        } else if info["encrypted_sms"] != nil || info["msg_id"] != nil {
            // Old relays may send a generic alert with an entire SIM label.
            mutable.title = "新短信"
            if let slot = info["slot_index"] as? Int, (0...1).contains(slot),
               let sub = info["sub_id"] as? Int, sub >= 0 {
                mutable.title += " · 卡 \(slot + 1)"
            }
            mutable.subtitle = ""
        }
        mutable.categoryIdentifier = ""
        delivery.finish(mutable)
    }

    private func present(_ sms: DecryptedSMSPayload, content: UNMutableNotificationContent, delivery: Delivery) {
        let store = LocalBridgeStore.shared
        let stored = store.upsertInboundSMS(msgId: sms.msg_id, subId: sms.sub_id, slotIndex: sms.slot_index,
                                            simLabel: sms.sim_label, sender: sms.sender, body: sms.body,
                                            timestampMs: sms.timestamp_ms)
        let number = SMSRouting.recipient(sms.sender)
        let contact = number.flatMap(Identity.lookup)
        let title = SMSRouting.notificationTitle(sender: sms.sender, contactName: contact?.name,
            region: contact == nil ? PhoneRegion.label(for: sms.sender) : nil,
            slotIndex: sms.sub_id >= 0 ? sms.slot_index : nil, isFlash: sms.is_flash_sms)
        content.title = title
        content.subtitle = ""
        content.body = sms.body
        var info = content.userInfo
        info["sender"] = sms.sender
        info["sub_id"] = Int(sms.sub_id)
        info["sim_label"] = sms.sim_label
        info["msg_id"] = sms.msg_id
        let otp = OtpExtractor.extract(from: sms.body)
        info["extracted_otp"] = otp
        content.userInfo = info
        content.categoryIdentifier = otp == nil ? SMSNotification.plain : SMSNotification.otp
        content.threadIdentifier = Identity.thread(sender: number ?? sms.sender, subscription: sms.sub_id)

        func reconcile() -> Bool {
            if stored {
                content.badge = store.unreadInboundCountIfAvailable().map { NSNumber(value: $0) }
            }
            switch stored ? store.inboundState(sms.msg_id) : .unavailable {
            case .deleted:
                content.title = "短信已删除"
                content.body = ""
                content.categoryIdentifier = SMSNotification.deleted
                content.userInfo = ["msg_id": sms.msg_id]
                fallthrough
            case .read:
                content.interruptionLevel = .passive
                content.sound = nil
                return false
            default:
                content.interruptionLevel = .timeSensitive
                return true
            }
        }
        guard reconcile(), !sms.sender.isEmpty, sms.sender != "Unknown" else {
            delivery.finish(content)
            return
        }
        // Complete even if the OS cannot provide the communication presentation.
        if let snapshot = content.copy() as? UNNotificationContent { delivery.save(snapshot) }
        let avatar = Identity.avatar(contact, service: (number?.count ?? 0) < 7 || otp != nil)
        let person = INPerson(personHandle: INPersonHandle(value: number ?? sms.sender,
                                type: number == nil ? .unknown : .phoneNumber),
                              nameComponents: nil, displayName: title, image: avatar,
                              contactIdentifier: contact?.identifier, customIdentifier: nil)
        // Only the local notification carries message text. Do not donate an
        // OTP, SMS body or carrier label as SiriKit intent content.
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText,
            content: nil, speakableGroupName: nil, conversationIdentifier: content.threadIdentifier,
            serviceName: nil, sender: person, attachments: nil)
        if let avatar { intent.setImage(avatar, forParameterNamed: \.sender) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.identifier = sms.msg_id
        // The framework may complete on the queue that called didReceive.
        // Never block that queue. Race the donation against a short fallback.
        let result = Donation { donated in
            guard reconcile(), donated, let updated = try? content.updating(from: intent) else {
                delivery.finish(content)
                return
            }
            delivery.finish(updated)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(650)) {
            result.complete(success: false)
        }
        interaction.donate { error in
            result.complete(success: error == nil)
        }
    }

    public override func serviceExtensionTimeWillExpire() {
        let current = lock.withLock { delivery }
        current?.finish()
    }
}

private final class Donation: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: ((Bool) -> Void)?

    init(_ completion: @escaping (Bool) -> Void) { self.completion = completion }

    func complete(success: Bool) {
        let finish = lock.withLock {
            defer { completion = nil }
            return completion
        }
        finish?(success)
    }
}

/// Look up only this sender with the existing authorization. Never prompt or
/// enumerate the address book from a lock-screen notification.
private struct Identity {
    let name: String
    let identifier: String
    let thumbnail: Data?

    static func lookup(_ number: String) -> Self? {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if #available(iOS 18, *) {
            guard status == .authorized || status == .limited else { return nil }
        } else if status != .authorized { return nil }
        let predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: number))
        let keys: [any CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
        guard let matches = try? CNContactStore().unifiedContacts(matching: predicate, keysToFetch: keys) else { return nil }
        let canonical = PhoneNumberNormalizer.normalize(number)
        let exact = matches.filter { item in
            item.phoneNumbers.contains { PhoneNumberNormalizer.normalize($0.value.stringValue) == canonical }
        }
        guard exact.count == 1, let contact = exact.first,
              let name = CNContactFormatter.string(from: contact, style: .fullName)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return Self(name: name, identifier: contact.identifier, thumbnail: contact.thumbnailImageData)
    }

    static func thread(sender: String, subscription: Int32) -> String {
        let key = SMSRouting.recipient(sender).map(PhoneNumberNormalizer.normalize) ?? sender
        return "sms.\(subscription)." + SHA256.hash(data: Data(key.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }

    static func avatar(_ contact: Self?, service: Bool) -> INImage? {
        if let data = contact?.thumbnail, !data.isEmpty { return INImage(imageData: data) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rect = CGRect(x: 0, y: 0, width: 144, height: 144)
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            let gray = UIColor(red: 0.56, green: 0.58, blue: 0.64, alpha: 1)
            let violet = UIColor(red: 0.38, green: 0.44, blue: 0.68, alpha: 1)
            (contact == nil && service ? violet : gray).setFill()
            context.fill(rect)
            if let initial = contact?.name.first {
                let text = String(initial).uppercased() as NSString
                let attrs: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.white,
                                                          .font: UIFont.systemFont(ofSize: 66, weight: .medium)]
                let size = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: (144 - size.width) / 2, y: (144 - size.height) / 2), withAttributes: attrs)
            } else {
                let config = UIImage.SymbolConfiguration(pointSize: 68, weight: .medium)
                let icon = UIImage(systemName: service ? "message.fill" : "person.fill", withConfiguration: config)?
                    .withTintColor(.white, renderingMode: .alwaysOriginal)
                if let icon { icon.draw(at: CGPoint(x: (144 - icon.size.width) / 2, y: (144 - icon.size.height) / 2)) }
            }
        }
        return image.pngData().map { INImage(imageData: $0) }
    }
}
