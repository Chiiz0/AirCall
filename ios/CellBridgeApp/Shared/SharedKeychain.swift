import Foundation
import Security

/// App Group shared Keychain & UserDefaults accessor shared between `CellBridgeApp` and `NotificationServiceExt`.
public enum SharedKeychain {
    public static let appGroupIdentifier = "group.com.cellbridge.shared"
    private static let serviceName = "com.cellbridge.shared.credentials"

    private enum Keys {
        static let smsAESKeyB64 = "sms_aes_256_gcm_key_b64"
        static let iosSignedJWT = "ios_ed25519_jwt"
        static let serverWSSURL = "server_wss_url"
        static let callUIMode = "call_ui_mode"
        static let deviceID = "ios_device_id"
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupIdentifier) ?? .standard
    }

    public static var serverWSSURL: String {
        get {
            sharedDefaults.string(forKey: Keys.serverWSSURL)
                ?? "wss://127.0.0.1:8443/ws?role=ios&format=json"
        }
        set {
            sharedDefaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.serverWSSURL)
        }
    }

    public static var callUIModeRaw: String {
        get { sharedDefaults.string(forKey: Keys.callUIMode) ?? "auto" }
        set { sharedDefaults.set(newValue, forKey: Keys.callUIMode) }
    }

    public static var deviceID: String {
        if let existing = sharedDefaults.string(forKey: Keys.deviceID), !existing.isEmpty {
            return existing
        }
        let generated = "iphone-\(UUID().uuidString.prefix(8).lowercased())"
        sharedDefaults.set(generated, forKey: Keys.deviceID)
        return generated
    }

    public static var iosSignedJWT: String {
        get { readString(account: Keys.iosSignedJWT) ?? sharedDefaults.string(forKey: Keys.iosSignedJWT) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.iosSignedJWT, value: trimmed)
            sharedDefaults.set(trimmed, forKey: Keys.iosSignedJWT)
        }
    }

    public static var smsAESKeyBase64: String {
        get { readString(account: Keys.smsAESKeyB64) ?? sharedDefaults.string(forKey: Keys.smsAESKeyB64) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.smsAESKeyB64, value: trimmed)
            sharedDefaults.set(trimmed, forKey: Keys.smsAESKeyB64)
        }
    }

    public static func loadSMSKeyData() -> Data? {
        let b64 = smsAESKeyBase64
        guard !b64.isEmpty, let data = Data(base64Encoded: b64), data.count == 32 else {
            return nil
        }
        return data
    }

    private static func writeString(account: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }

        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        _ = SecItemAdd(attrs as CFDictionary, nil)
    }

    private static func readString(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
