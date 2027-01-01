import CryptoKit
import Foundation

/// Decrypted APNs SMS payload matching Go `push.EncryptedSMSEnvelope`.
public struct DecryptedSMSPayload: Codable, Hashable, Sendable {
    public var msg_id: String
    public var sub_id: Int32
    public var slot_index: Int32
    public var sim_label: String
    public var sender: String
    public var body: String
    public var timestamp_ms: Int64
    public var is_flash_sms: Bool

    public init(
        msg_id: String,
        sub_id: Int32,
        slot_index: Int32,
        sim_label: String,
        sender: String,
        body: String,
        timestamp_ms: Int64,
        is_flash_sms: Bool = false
    ) {
        self.msg_id = msg_id
        self.sub_id = sub_id
        self.slot_index = slot_index
        self.sim_label = sim_label
        self.sender = sender
        self.body = body
        self.timestamp_ms = timestamp_ms
        self.is_flash_sms = is_flash_sms
    }
}

/// Decrypted PushKit VoIP incoming call payload matching Go `push.VoIPCallPayload`.
public struct DecryptedVoIPPayload: Codable, Hashable, Sendable {
    public var call_id: String
    public var caller_number: String
    public var caller_name: String?
    public var sub_id: Int32
    public var slot_index: Int32
    public var sim_label: String
    public var sdp_offer: String?
    public var sent_at_ms: Int64

    public init(
        call_id: String,
        caller_number: String,
        caller_name: String? = nil,
        sub_id: Int32 = 1,
        slot_index: Int32 = 0,
        sim_label: String = "SIM1",
        sdp_offer: String? = nil,
        sent_at_ms: Int64 = 0
    ) {
        self.call_id = call_id
        self.caller_number = caller_number
        self.caller_name = caller_name
        self.sub_id = sub_id
        self.slot_index = slot_index
        self.sim_label = sim_label
        self.sdp_offer = sdp_offer
        self.sent_at_ms = sent_at_ms
    }
}

/// Decrypted APNs hardware/system alert payload matching Go `push.EncryptedAlertEnvelope`.
public struct DecryptedAlertPayload: Codable, Hashable, Sendable {
    public var alert_id: String
    public var severity: String
    public var title: String
    public var body: String
    public var timestamp_ms: Int64

    public init(
        alert_id: String,
        severity: String,
        title: String,
        body: String,
        timestamp_ms: Int64
    ) {
        self.alert_id = alert_id
        self.severity = severity
        self.title = title
        self.body = body
        self.timestamp_ms = timestamp_ms
    }
}

public enum SmsCryptoError: Error, Sendable {
    case invalidKeyLength
    case invalidBase64
    case sealedBoxCorrupted
}

/// End-to-end AES-256-GCM payload cipher compatible with Go `server/internal/push/crypto.go`.
/// Protects SMS OTPs, VoIP PushKit caller metadata, and hardware alerts across both direct APNs and the Official App Store Push Relay.
public enum SmsCrypto {

    private static func openJSON<T: Decodable>(_ type: T.Type, combinedBase64: String, keyData: Data) throws -> T {
        guard keyData.count == 32 else {
            throw SmsCryptoError.invalidKeyLength
        }
        guard let combined = Data(base64Encoded: combinedBase64) else {
            throw SmsCryptoError.invalidBase64
        }
        let symmetricKey = SymmetricKey(data: keyData)
        let sealedBox = try AES.GCM.SealedBox(combined: combined)
        let plaintext = try AES.GCM.open(sealedBox, using: symmetricKey)
        return try JSONDecoder().decode(T.self, from: plaintext)
    }

    private static func sealJSON<T: Encodable>(_ payload: T, keyData: Data) throws -> String {
        guard keyData.count == 32 else {
            throw SmsCryptoError.invalidKeyLength
        }
        let plaintext = try JSONEncoder().encode(payload)
        let symmetricKey = SymmetricKey(data: keyData)
        let sealed = try AES.GCM.seal(plaintext, using: symmetricKey)
        guard let combined = sealed.combined else {
            throw SmsCryptoError.sealedBoxCorrupted
        }
        return combined.base64EncodedString()
    }

    /// Decrypts a Base64 `nonce(12B) || ciphertext || tag(16B)` sealed box into `DecryptedSMSPayload`.
    public static func decrypt(combinedBase64: String, keyData: Data) throws -> DecryptedSMSPayload {
        try openJSON(DecryptedSMSPayload.self, combinedBase64: combinedBase64, keyData: keyData)
    }

    /// Encrypts a `DecryptedSMSPayload` into Base64 combined format.
    public static func encrypt(payload: DecryptedSMSPayload, keyData: Data) throws -> String {
        try sealJSON(payload, keyData: keyData)
    }

    /// Decrypts an end-to-end encrypted PushKit `encrypted_voip` payload synchronously (<0.1ms).
    public static func decryptVoIP(combinedBase64: String, keyData: Data) throws -> DecryptedVoIPPayload {
        try openJSON(DecryptedVoIPPayload.self, combinedBase64: combinedBase64, keyData: keyData)
    }

    /// Encrypts a `DecryptedVoIPPayload` into Base64 combined format.
    public static func encryptVoIP(payload: DecryptedVoIPPayload, keyData: Data) throws -> String {
        try sealJSON(payload, keyData: keyData)
    }

    /// Decrypts an end-to-end encrypted `encrypted_alert` payload.
    public static func decryptAlert(combinedBase64: String, keyData: Data) throws -> DecryptedAlertPayload {
        try openJSON(DecryptedAlertPayload.self, combinedBase64: combinedBase64, keyData: keyData)
    }

    /// Encrypts a `DecryptedAlertPayload` into Base64 combined format.
    public static func encryptAlert(payload: DecryptedAlertPayload, keyData: Data) throws -> String {
        try sealJSON(payload, keyData: keyData)
    }
}
