import Foundation
import UIKit
import UserNotifications

/// Registers APNs Time-Sensitive alert permissions and lock-screen OTP Copy + Quick Reply actions.
@MainActor
public final class APNsPushManager: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = APNsPushManager()

    public static let categoryOTP = SMSNotification.otp
    public static let categoryPlainSMS = SMSNotification.plain
    public static let actionCopyOTP = "COPY_OTP_ACTION"
    public static let actionQuickReply = "QUICK_REPLY_ACTION"

    public var onAlertTokenUpdated: ((String) -> Void)?
    public var onForegroundNotificationArrived: (() -> Void)?
    public var onNotificationTappedForThread: ((_ peerNumber: String, _ subID: Int32?) -> Void)?
    public var onQuickReplySubmitted: ((_ recipient: String, _ subID: Int32, _ body: String) async -> Void)?
    private var updatingBadge = false
    private var needsBadgeRefresh = false

    private override init() {
        super.init()
    }

    public func configureCategoriesAndRequestPermission() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let copyAction = UNNotificationAction(
            identifier: Self.actionCopyOTP,
            title: "复制验证码",
            options: []
        )
        let replyAction = UNTextInputNotificationAction(
            identifier: Self.actionQuickReply,
            title: "快捷回复",
            options: [],
            textInputButtonTitle: "发送",
            textInputPlaceholder: "使用原 SIM 卡回复短信..."
        )

        let otpCategory = UNNotificationCategory(
            identifier: Self.categoryOTP,
            actions: [copyAction, replyAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let plainCategory = UNNotificationCategory(
            identifier: Self.categoryPlainSMS,
            actions: [replyAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        center.setNotificationCategories([otpCategory, plainCategory])

        center.requestAuthorization(options: [.alert, .sound, .badge, .timeSensitive]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async {
                UIApplication.shared.registerForRemoteNotifications()
                APNsPushManager.shared.refreshSMSBadge()
            }
        }
    }

    /// Serialize writes and recheck SQLite after each completion. An extension
    /// can receive another SMS while a previous badge write is in flight.
    func refreshSMSBadge() {
        needsBadgeRefresh = true
        guard !updatingBadge else { return }
        updatingBadge = true
        Task { @MainActor in
            defer { updatingBadge = false }
            while needsBadgeRefresh {
                needsBadgeRefresh = false
                guard let unread = LocalBridgeStore.shared.unreadInboundCountIfAvailable() else { return }
                do {
                    try await UNUserNotificationCenter.current().setBadgeCount(unread)
                } catch {
                    // Permission can still be pending at launch. A grant or the
                    // next foreground refresh will retry with a fresh count.
                    continue
                }
                if let latest = LocalBridgeStore.shared.unreadInboundCountIfAvailable(), latest != unread {
                    needsBadgeRefresh = true
                }
            }
        }
    }

    public func didRegisterForRemoteNotifications(deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        onAlertTokenUpdated?(hex)
    }

    /// Passing no IDs reconciles late alerts after the app returns to the foreground.
    /// Only an explicit deletion lets us remove an alert without a matching database row.
    func removeDeliveredSMS(_ messageIDs: Set<String>? = nil) {
        guard messageIDs?.isEmpty != true else { return }
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let identifiers = notifications.compactMap { notification -> String? in
                let request = notification.request
                let content = request.content
                guard let id = SMSNotification.messageID(category: content.categoryIdentifier, userInfo: content.userInfo),
                      messageIDs?.contains(id) != false else { return nil }
                // Fetching delivered notifications is asynchronous. Respect a
                // subsequent "mark unread" and keep alerts if the store is offline.
                switch LocalBridgeStore.shared.inboundState(id) {
                case .read, .deleted: return request.identifier
                case .missing: return messageIDs == nil ? nil : request.identifier
                case .unread, .unavailable: return nil
                }
            }
            if !identifiers.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Task { @MainActor in
            APNsPushManager.shared.onForegroundNotificationArrived?()
        }
        let content = notification.request.content
        if let id = SMSNotification.messageID(category: content.categoryIdentifier, userInfo: content.userInfo) {
            let state = LocalBridgeStore.shared.inboundState(id)
            if state == .read || state == .deleted {
                completionHandler([])
                return
            }
        }
        // Foreground delivery uses the current SQLite count via refreshSMSBadge().
        completionHandler([.banner, .list, .sound])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let otp = userInfo["extracted_otp"] as? String
        let sender = (userInfo["sender"] as? String) ?? ""
        let subID: Int32? = if let num = userInfo["sub_id"] as? NSNumber {
            num.int32Value
        } else if let str = userInfo["sub_id"] as? String, let parsed = Int32(str) {
            parsed
        } else {
            nil
        }
        let actionID = response.actionIdentifier
        let replyText = (response as? UNTextInputNotificationResponse)?.userText

        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "CellBridgeQuickReply") {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
            defer {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                }
            }

            switch actionID {
            case Self.actionCopyOTP:
                if let otp, !otp.isEmpty {
                    UIPasteboard.general.string = otp
                }
            case Self.actionQuickReply:
                if let subID, let replyText, !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sender.isEmpty {
                    await APNsPushManager.shared.onQuickReplySubmitted?(sender, subID, replyText)
                }
            case UNNotificationDefaultActionIdentifier:
                if !sender.isEmpty {
                    APNsPushManager.shared.onNotificationTappedForThread?(sender, subID)
                }
            default:
                break
            }
            done()
        }
    }
}
