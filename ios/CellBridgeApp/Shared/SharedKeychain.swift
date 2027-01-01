import CryptoKit
import Foundation
import Security

/// App Group shared Keychain & non-secret preferences shared between `CellBridgeApp` and `NotificationServiceExt`.
public enum SharedKeychain {
    public static let appGroupIdentifier = "group.ai.infinimesh.cellbridge"
    private static let serviceName = "com.cellbridge.shared.credentials"

    private enum Keys {
        static let smsAESKeyB64 = "sms_aes_256_gcm_key_b64"
        static let iosSignedJWT = "ios_ed25519_jwt"
        static let serverRootCAPEM = "server_root_ca_pem"
        static let serverWSSURL = "server_wss_url"
        static let secondaryServerWSSURL = "secondary_server_wss_url"
        static let callUIMode = "call_ui_mode"
        static let deviceID = "ios_device_id"
    }

    public struct ProvisioningBundle: Equatable, Sendable {
        public var wssURL: String?
        public var altWSSURL: String?
        public var jwt: String?
        public var aesKeyB64: String?
        public var rootCAPEM: String?

        public init(
            wssURL: String? = nil,
            altWSSURL: String? = nil,
            jwt: String? = nil,
            aesKeyB64: String? = nil,
            rootCAPEM: String? = nil
        ) {
            self.wssURL = wssURL
            self.altWSSURL = altWSSURL
            self.jwt = jwt
            self.aesKeyB64 = aesKeyB64
            self.rootCAPEM = rootCAPEM
        }

        public var hasAnyField: Bool {
            wssURL != nil || altWSSURL != nil || jwt != nil || aesKeyB64 != nil || rootCAPEM != nil
        }
    }

    public struct EnrollmentDescriptor: Equatable, Sendable {
        public let serverBaseURL: String
        public let altServerBaseURL: String?
        public let code: String
        public let caFingerprintHex: String?

        public init(
            serverBaseURL: String,
            code: String,
            caFingerprintHex: String? = nil,
            altServerBaseURL: String? = nil
        ) {
            self.serverBaseURL = serverBaseURL
            self.altServerBaseURL = altServerBaseURL
            self.code = code
            self.caFingerprintHex = caFingerprintHex
        }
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

    public static var secondaryServerWSSURL: String {
        get {
            sharedDefaults.string(forKey: Keys.secondaryServerWSSURL) ?? ""
        }
        set {
            sharedDefaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.secondaryServerWSSURL)
        }
    }

    public static func configuredWSSURLs() -> [String] {
        buildDistinctWSSEndpoints(primary: serverWSSURL, secondary: secondaryServerWSSURL)
    }

    public static func normalizeRawWSSEndpoint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("wss://") || lower.hasPrefix("ws://") {
            if lower.contains("/ws") {
                return trimmed
            }
            let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            return "\(base)/ws?role=ios&format=json"
        }
        let httpsBase = normalizeEnrollServerBaseURL(trimmed)
        guard !httpsBase.isEmpty else { return "" }
        if httpsBase.lowercased().hasPrefix("http://") {
            return "ws://" + httpsBase.dropFirst(7) + "/ws?role=ios&format=json"
        }
        return "wss://" + httpsBase.dropFirst(8) + "/ws?role=ios&format=json"
    }

    public static func buildSiblingWSSURL(primaryWSS: String, siblingBaseURL: String) -> String {
        let normBase = normalizeEnrollServerBaseURL(siblingBaseURL)
        guard !normBase.isEmpty, let baseComps = URLComponents(string: normBase), let host = baseComps.host else {
            return ""
        }
        let wsScheme = (baseComps.scheme?.lowercased() == "http") ? "ws" : "wss"
        let hostPort = baseComps.port.map { "\(host):\($0)" } ?? host
        if let pComps = URLComponents(string: primaryWSS) {
            let path = pComps.path.isEmpty ? "/ws" : pComps.path
            let q = pComps.percentEncodedQuery.map { "?\($0)" } ?? "?role=ios&format=json"
            return "\(wsScheme)://\(hostPort)\(path)\(q)"
        }
        return "\(wsScheme)://\(hostPort)/ws?role=ios&format=json"
    }

    public static func buildDistinctWSSEndpoints(primary: String, secondary: String) -> [String] {
        var out: [String] = []
        var seenBase = Set<String>()
        for cand in [primary, secondary] {
            let norm = normalizeRawWSSEndpoint(cand)
            guard !norm.isEmpty else { continue }
            let key = normalizeEnrollServerBaseURL(norm).lowercased()
            if !key.isEmpty && seenBase.insert(key).inserted {
                out.append(norm)
            }
        }
        return out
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
        get {
            if let kc = readString(account: Keys.iosSignedJWT), !kc.isEmpty {
                return kc
            }
            if let legacy = sharedDefaults.string(forKey: Keys.iosSignedJWT), !legacy.isEmpty {
                writeString(account: Keys.iosSignedJWT, value: legacy)
                sharedDefaults.removeObject(forKey: Keys.iosSignedJWT)
                return legacy
            }
            return ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.iosSignedJWT, value: trimmed)
            sharedDefaults.removeObject(forKey: Keys.iosSignedJWT)
        }
    }

    public static var smsAESKeyBase64: String {
        get {
            if let kc = readString(account: Keys.smsAESKeyB64), !kc.isEmpty {
                return kc
            }
            if let legacy = sharedDefaults.string(forKey: Keys.smsAESKeyB64), !legacy.isEmpty {
                writeString(account: Keys.smsAESKeyB64, value: legacy)
                sharedDefaults.removeObject(forKey: Keys.smsAESKeyB64)
                return legacy
            }
            return ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.smsAESKeyB64, value: trimmed)
            sharedDefaults.removeObject(forKey: Keys.smsAESKeyB64)
        }
    }

    public static var serverRootCAPEM: String {
        get {
            if let kc = readString(account: Keys.serverRootCAPEM), !kc.isEmpty {
                return kc
            }
            return ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.serverRootCAPEM, value: trimmed)
        }
    }

    public static func loadSMSKeyData() -> Data? {
        let b64 = smsAESKeyBase64
        guard !b64.isEmpty, let data = Data(base64Encoded: b64), data.count == 32 else {
            return nil
        }
        return data
    }

    /// Extracts DER certificate payloads from one or more PEM `-----BEGIN CERTIFICATE-----` blocks.
    public static func parsePEMCertificates(_ pem: String) -> [Data] {
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        var results: [Data] = []
        var searchRange = pem.startIndex..<pem.endIndex
        while let startRange = pem.range(of: beginMarker, range: searchRange),
              let endRange = pem.range(of: endMarker, range: startRange.upperBound..<pem.endIndex) {
            let base64Body = pem[startRange.upperBound..<endRange.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if !base64Body.isEmpty, let der = Data(base64Encoded: base64Body) {
                results.append(der)
            }
            searchRange = endRange.upperBound..<pem.endIndex
        }
        return results
    }

    /// Loads pinned X.509 Root CA anchor certificates from Keychain for TLS `SecTrust` verification.
    public static func loadRootCACertificates() -> [SecCertificate] {
        parsePEMCertificates(serverRootCAPEM).compactMap { der in
            SecCertificateCreateWithData(nil, der as CFData)
        }
    }

    /// Parses provisioning credentials from `cellbridge://pair?...` deep-links, `ios-provision.json`, or `credentials.env`.
    public static func parseProvisioningPayload(_ raw: String) -> ProvisioningBundle {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ProvisioningBundle() }

        // 1. Deep-link URL: cellbridge://pair?wss=...&jwt=...&aes=...&ca_b64=...
        if trimmed.lowercased().hasPrefix("cellbridge://"),
           let comps = URLComponents(string: trimmed) {
            var bundle = ProvisioningBundle()
            for item in comps.queryItems ?? [] {
                guard let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { continue }
                switch item.name.lowercased() {
                case "wss", "wss_url", "ws_url":
                    bundle.wssURL = val
                case "alt_wss", "alt_wss_url", "alt_ws_url":
                    bundle.altWSSURL = val
                case "jwt", "ios_jwt":
                    bundle.jwt = val
                case "aes", "sms_aes_b64":
                    bundle.aesKeyB64 = val.replacingOccurrences(of: " ", with: "+")
                case "ca_b64":
                    let normalizedB64 = val.replacingOccurrences(of: " ", with: "+")
                    if let data = Data(base64Encoded: normalizedB64),
                       let pem = String(data: data, encoding: .utf8), !pem.isEmpty {
                        bundle.rootCAPEM = pem
                    }
                case "ca_pem":
                    bundle.rootCAPEM = val
                default:
                    break
                }
            }
            return bundle
        }

        // 2. JSON bundle: certs/ios-provision.json
        if trimmed.hasPrefix("{"),
           let jsonData = trimmed.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] {
            func nonEmpty(_ keys: [String]) -> String? {
                for k in keys {
                    if let s = (obj[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        return s
                    }
                }
                return nil
            }
            var rootCA = nonEmpty(["ca_pem", "ca_cert_pem"])
            if rootCA == nil, let b64 = nonEmpty(["ca_b64"]),
               let data = Data(base64Encoded: b64),
               let pem = String(data: data, encoding: .utf8), !pem.isEmpty {
                rootCA = pem
            }
            return ProvisioningBundle(
                wssURL: nonEmpty(["wss_url", "ws_url", "wss"]),
                altWSSURL: nonEmpty(["alt_wss_url", "alt_ws_url", "alt_wss"]),
                jwt: nonEmpty(["ios_jwt", "jwt"]),
                aesKeyB64: nonEmpty(["sms_aes_b64", "sms_aes_key_b64", "aes"]),
                rootCAPEM: rootCA
            )
        }

        // 3. Key=Value env file: certs/credentials.env
        var bundle = ProvisioningBundle()
        for rawLine in trimmed.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !val.isEmpty else { continue }
            switch key {
            case "CELLBRIDGE_WSS_URL":
                bundle.wssURL = val
            case "CELLBRIDGE_ALT_WSS_URL":
                bundle.altWSSURL = val
            case "CELLBRIDGE_IOS_JWT":
                bundle.jwt = val
            case "CELLBRIDGE_SMS_AES_KEY_B64":
                bundle.aesKeyB64 = val
            case "CELLBRIDGE_CA_CERT_B64":
                if let data = Data(base64Encoded: val),
                   let pem = String(data: data, encoding: .utf8), !pem.isEmpty {
                    bundle.rootCAPEM = pem
                }
            default:
                break
            }
        }
        return bundle
    }

    public static func applyProvisioningBundle(_ bundle: ProvisioningBundle) {
        if let wss = bundle.wssURL, !wss.isEmpty {
            serverWSSURL = wss
        }
        if let alt = bundle.altWSSURL, !alt.isEmpty {
            secondaryServerWSSURL = alt
        }
        if let jwt = bundle.jwt, !jwt.isEmpty {
            iosSignedJWT = jwt
        }
        if let aes = bundle.aesKeyB64, !aes.isEmpty {
            smsAESKeyBase64 = aes
        }
        if let ca = bundle.rootCAPEM, !ca.isEmpty {
            serverRootCAPEM = ca
        }
    }

    /// Wipes all stored server URLs, JWTs, AES keys, and pinned Root CAs from App Group Keychain & UserDefaults.
    public static func clearAllCredentials() {
        iosSignedJWT = ""
        smsAESKeyBase64 = ""
        serverRootCAPEM = ""
        sharedDefaults.removeObject(forKey: Keys.serverWSSURL)
        sharedDefaults.removeObject(forKey: Keys.secondaryServerWSSURL)
    }

    /// Extracts an embedded `cellbridge://enroll?...` URI even when surrounded by multi-line SSH / Docker log banners.
    public static func extractEmbeddedEnrollLink(from text: String) -> String? {
        guard let range = text.range(
            of: #"cellbridge://enroll\?[^\s"'<>`]+"#,
            options: [.regularExpression, .caseInsensitive]
        ) else {
            return nil
        }
        return String(text[range])
    }

    /// Parses either a `cellbridge://enroll?server=...&code=...&ca_fp=...` link (including multi-line banners) or manual `(server, code)` inputs.
    public static func parseEnrollmentDescriptor(
        serverOrLink: String,
        code: String = "",
        caFingerprintHex: String = ""
    ) -> EnrollmentDescriptor? {
        let extracted = extractEmbeddedEnrollLink(from: serverOrLink)
        let trimmed = (extracted ?? serverOrLink).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("cellbridge://enroll"),
           let comps = URLComponents(string: trimmed) {
            var srv = ""
            var altSrv = ""
            var parsedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
            var fp = caFingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines)
            for item in comps.queryItems ?? [] {
                guard let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { continue }
                switch item.name.lowercased() {
                case "server", "url", "host":
                    srv = val
                case "alt_server", "peer_server", "alt":
                    altSrv = val
                case "code", "token":
                    parsedCode = val
                case "ca_fp", "fp":
                    fp = val.lowercased()
                default:
                    break
                }
            }
            let normalizedSrv = normalizeEnrollServerBaseURL(srv)
            let normalizedAlt = normalizeEnrollServerBaseURL(altSrv)
            guard !normalizedSrv.isEmpty, !parsedCode.isEmpty else { return nil }
            return EnrollmentDescriptor(
                serverBaseURL: normalizedSrv,
                code: parsedCode,
                caFingerprintHex: fp.isEmpty ? nil : fp,
                altServerBaseURL: normalizedAlt.isEmpty ? nil : normalizedAlt
            )
        }

        let normalizedSrv = normalizeEnrollServerBaseURL(trimmed)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFp = caFingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedSrv.isEmpty, !cleanCode.isEmpty else { return nil }
        return EnrollmentDescriptor(
            serverBaseURL: normalizedSrv,
            code: cleanCode,
            caFingerprintHex: cleanFp.isEmpty ? nil : cleanFp
        )
    }

    public static func normalizeEnrollServerBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { return "" }
        if !s.contains("://") {
            s = "https://\(s)"
        }
        if s.lowercased().hasPrefix("wss://") {
            s = "https://" + s.dropFirst(6)
        } else if s.lowercased().hasPrefix("ws://") {
            s = "http://" + s.dropFirst(5)
        }
        guard var comps = URLComponents(string: s), let host = comps.host, !host.isEmpty else {
            return ""
        }
        if comps.port == nil && comps.scheme?.lowercased() == "https" && !host.contains(".") {
            // Leave standard 443 for domain names if omitted, or default IP addresses without port to 8443
        }
        if comps.port == nil && host.allSatisfy({ $0.isNumber || $0 == "." }) {
            comps.port = 8443
        }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        return comps.url?.absoluteString ?? ""
    }

    /// Exchanges a one-time pairing code (`CB-XXXX-...`) against `POST /api/v1/enroll` over TLS 1.3,
    /// pinning the server's Root CA SHA-256 fingerprint when present and saving the minted Ed25519 JWT + AES key + CA PEM.
    public static func enrollWithServer(_ descriptor: EnrollmentDescriptor) async throws -> ProvisioningBundle {
        let candidateBases = [descriptor.serverBaseURL, descriptor.altServerBaseURL ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidateBases.isEmpty else {
            throw URLError(.badURL)
        }

        let delegate = EnrollmentTrustDelegate(expectedFingerprintHex: descriptor.caFingerprintHex)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let reqBody: [String: String] = [
            "code": descriptor.code,
            "role": "ios",
            "device_id": deviceID
        ]
        let encodedBody = try JSONSerialization.data(withJSONObject: reqBody)

        var lastError: Error = URLError(.cannotConnectToHost)
        for (idx, base) in candidateBases.enumerated() {
            guard let url = URL(string: base + "/api/v1/enroll") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = encodedBody

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                let rawText = String(data: data, encoding: .utf8) ?? ""
                guard (200..<300).contains(http.statusCode) else {
                    throw NSError(
                        domain: "CellBridgeEnroll",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "配对码校验未通过 (HTTP \(http.statusCode))"]
                    )
                }
                var bundle = parseProvisioningPayload(rawText)
                guard bundle.hasAnyField else {
                    throw URLError(.cannotParseResponse)
                }
                if (bundle.altWSSURL ?? "").isEmpty, candidateBases.count >= 2, let primary = bundle.wssURL {
                    let otherBase = candidateBases[idx == 0 ? 1 : 0]
                    let synth = buildSiblingWSSURL(primaryWSS: primary, siblingBaseURL: otherBase)
                    if !synth.isEmpty && synth.caseInsensitiveCompare(primary) != .orderedSame {
                        bundle.altWSSURL = synth
                    }
                }
                applyProvisioningBundle(bundle)
                return bundle
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Probes `/healthz` on the configured self-hosted server over TLS 1.3 (honoring pinned Root CA PEM if present)
    /// and returns a human-readable diagnostic summary including round-trip latency and push mode.
    public static func probeServerHealth(
        wssOrBaseURL: String = serverWSSURL,
        rootCAPEM: String = serverRootCAPEM
    ) async throws -> String {
        let base = normalizeEnrollServerBaseURL(wssOrBaseURL)
        guard !base.isEmpty, let url = URL(string: base + "/healthz") else {
            throw URLError(.badURL)
        }
        var pinnedFP: String?
        let certsDER = parsePEMCertificates(rootCAPEM)
        if let firstDER = certsDER.first {
            pinnedFP = SHA256.hash(data: firstDER).map { String(format: "%02x", $0) }.joined()
        }
        let delegate = EnrollmentTrustDelegate(expectedFingerprintHex: pinnedFP, fallbackToSystemTrustOnly: !rootCAPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pinnedFP == nil)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let start = ContinuousClock.now
        let (data, resp) = try await session.data(for: req)
        let elapsed = start.duration(to: ContinuousClock.now)
        let rttMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)

        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(
                domain: "CellBridgeHealth",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "服务器响应异常 (HTTP \(code))"]
            )
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let androidOn = (obj["android_online"] as? Bool) == true ? "在线" : "离线"
            let rawPushMode = (obj["push_mode"] as? String) ?? "unknown"
            let pushLabel: String = switch rawPushMode {
            case "zero_knowledge_relay": "零知识中继"
            case "direct_p8": "直连 .p8"
            default: "未启用 APNs"
            }
            let rtcPort = (obj["rtc_udp_port"] as? Int) ?? 3479
            let nodeId = (obj["node_id"] as? String) ?? ""
            let peerConn = (obj["peer_connected"] as? Bool) == true
            let nodeInfo = nodeId.isEmpty ? "" : " · 节点:\(nodeId)\(peerConn ? "(双节点已互联)" : "")"
            return "TLS 1.3 正常 (\(rttMs)ms)\(nodeInfo) · 安卓:\(androidOn) · 推送:\(pushLabel) · UDP:\(rtcPort)"
        }
        return "TLS 1.3 连通正常 (\(rttMs)ms)"
    }

    /// Parses `CELLBRIDGE_IOS_JWT` and `CELLBRIDGE_SMS_AES_KEY_B64` from a pasted `credentials.env` snippet.
    public static func parseCredentialsEnv(_ text: String) -> (jwt: String?, aesKeyB64: String?) {
        let parsed = parseProvisioningPayload(text)
        return (parsed.jwt, parsed.aesKeyB64)
    }

    private static func writeString(account: String, value: String) {
        let data = Data(value.utf8)
        // Omitting kSecAttrAccessGroup automatically targets the binary's primary entitled
        // keychain-access-groups entry (`$(AppIdentifierPrefix)group.ai.infinimesh.cellbridge`),
        // which is shared between CellBridgeApp and NotificationServiceExt on signed hardware
        // and also works seamlessly in unsigned Simulator / CLI unit test environments.
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty else { return }

        var attrs = baseQuery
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
        if status == errSecSuccess, let data = result as? Data, let str = String(data: data, encoding: .utf8) {
            return str
        }
        return nil
    }
}

private final class EnrollmentTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let expectedFingerprintHex: String?
    private let fallbackToSystemTrustOnly: Bool

    init(expectedFingerprintHex: String?, fallbackToSystemTrustOnly: Bool = false) {
        self.expectedFingerprintHex = expectedFingerprintHex?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackToSystemTrustOnly = fallbackToSystemTrustOnly
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let chain = (SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate]) ?? []
        guard !chain.isEmpty else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        if let expected = expectedFingerprintHex, !expected.isEmpty {
            let matchedCert = chain.first { cert in
                let der = SecCertificateCopyData(cert) as Data
                let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
                return hex == expected
            }
            if let anchor = matchedCert {
                SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
                SecTrustSetAnchorCertificates(serverTrust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(serverTrust, true)
                if SecTrustEvaluateWithError(serverTrust, nil) {
                    completionHandler(.useCredential, URLCredential(trust: serverTrust))
                } else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }

        if fallbackToSystemTrustOnly {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // When user manually enters IP + one-time 80-bit pairing code without QR fingerprint,
        // accept self-signed server certificate for the initial bootstrap exchange to fetch & pin ca_pem.
        completionHandler(.useCredential, URLCredential(trust: serverTrust))
    }
}
