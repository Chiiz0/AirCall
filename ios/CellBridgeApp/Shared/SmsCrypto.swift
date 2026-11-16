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

public enum SmsCryptoError: Error, Sendable {
    case invalidKeyLength
    case invalidBase64
    case sealedBoxCorrupted
}

/// End-to-end AES-256-GCM SMS payload cipher compatible with Go `server/internal/push/crypto.go`.
public enum SmsCrypto {

    /// Decrypts a Base64 `nonce(12B) || ciphertext || tag(16B)` sealed box into `DecryptedSMSPayload`.
    public static func decrypt(combinedBase64: String, keyData: Data) throws -> DecryptedSMSPayload {
        guard keyData.count == 32 else {
            throw SmsCryptoError.invalidKeyLength
        }
        guard let combined = Data(base64Encoded: combinedBase64) else {
            throw SmsCryptoError.invalidBase64
        }
        let symmetricKey = SymmetricKey(data: keyData)
        let sealedBox = try AES.GCM.SealedBox(combined: combined)
        let plaintext = try AES.GCM.open(sealedBox, using: symmetricKey)
        return try JSONDecoder().decode(DecryptedSMSPayload.self, from: plaintext)
    }

    /// Encrypts a `DecryptedSMSPayload` into Base64 combined format (used in local tests).
    public static func encrypt(payload: DecryptedSMSPayload, keyData: Data) throws -> String {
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
}
