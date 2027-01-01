import CryptoKit
import Foundation
import Network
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
        static let nodeSelection = "node_selection"
        static let nodeRegions = "verified_node_regions"
        static let lastBestWSSEndpoint = "last_best_wss_endpoint"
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

    public static var lastBestWSSEndpoint: String {
        get {
            sharedDefaults.string(forKey: Keys.lastBestWSSEndpoint) ?? ""
        }
        set {
            sharedDefaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.lastBestWSSEndpoint)
        }
    }

    public enum NodeRegion: String, Sendable {
        case domestic, international

        public var title: String { self == .domestic ? "国内节点" : "国际节点" }

        init?(marker: String) {
            switch marker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cn", "china", "domestic": self = .domestic
            case "global", "intl", "international", "overseas", "hk", "sg", "my", "us": self = .international
            default: return nil
            }
        }
    }

    private static let nodeRegionLock = NSLock()

    private static var verifiedNodeRegions: [String: String] {
        sharedDefaults.dictionary(forKey: Keys.nodeRegions) as? [String: String] ?? [:]
    }

    /// Resolves labels locally. Storage slots describe pairing order, never geography.
    public static func nodeRegion(for endpoint: String, nodeRegion: String = "", nodeID: String = "") -> NodeRegion? {
        if let reported = NodeRegion(marker: nodeRegion) ?? NodeRegion(marker: nodeID) { return reported }
        return localNodeRegion(for: endpoint, verified: verifiedNodeRegions)
    }

    static func localNodeRegion(for endpoint: String, verified: [String: String]) -> NodeRegion? {
        let base = normalizeEnrollServerBaseURL(endpoint).lowercased()
        if let saved = verified[base], let region = NodeRegion(rawValue: saved) { return region }
        switch URLComponents(string: base)?.host {
        case "aircall.infinimesh.cloud", "118.31.119.174": return .domestic
        case "aircall.ezcnet.com", "47.57.245.116": return .international
        default: return nil
        }
    }

    public static func nodeTitle(for endpoint: String) -> String {
        if let region = nodeRegion(for: endpoint) { return region.title }
        let host = compactHostPort(endpoint)
        return host.isEmpty ? "自建节点" : host
    }

    /// Only successful health responses can teach a region. Keep at most the configured origins,
    /// without paths or device queries. Concurrent probes must not overwrite one another's entries.
    private static func healthRegion(for base: String, response: [String: Any]?) -> NodeRegion? {
        let region = NodeRegion(marker: response?["node_region"] as? String ?? "")
            ?? NodeRegion(marker: response?["node_id"] as? String ?? "")
        guard let region else { return nodeRegion(for: base) }
        nodeRegionLock.withLock {
            let origins = [serverWSSURL, secondaryServerWSSURL].map { normalizeEnrollServerBaseURL($0).lowercased() }
            let key = normalizeEnrollServerBaseURL(base).lowercased()
            guard !key.isEmpty, origins.contains(key) else { return }
            let known = verifiedNodeRegions
            var updated = known.filter { origins.contains($0.key) }
            updated[key] = region.rawValue
            if updated != known { sharedDefaults.set(updated, forKey: Keys.nodeRegions) }
        }
        return region
    }

    public static func formatRegionalNodeSummary(
        nodeID: String,
        nodeRegion: String,
        hostPort: String,
        rttMs: Int
    ) -> String {
        let region = Self.nodeRegion(for: hostPort, nodeRegion: nodeRegion, nodeID: nodeID)
        return regionalSummary(region, hostPort: hostPort, rttMs: rttMs)
    }

    private static func regionalSummary(_ region: NodeRegion?, hostPort: String, rttMs: Int) -> String {
        let prefix = region.map { "\($0.title) · " } ?? ""
        return "\(prefix)\(hostPort) (\(rttMs)ms)"
    }

    public enum NodeSelection: String, CaseIterable, Sendable {
        case automatic, primary, secondary

        init(storedValue: String?) {
            self = storedValue.flatMap(Self.init(rawValue:)) ?? .automatic
        }

        // Removing a pinned alternate must not silently turn probing back on.
        func available(hasSecondary: Bool) -> Self {
            self == .secondary && !hasSecondary ? .primary : self
        }
    }

    public static var nodeSelection: NodeSelection {
        get {
            let stored = NodeSelection(storedValue: sharedDefaults.string(forKey: Keys.nodeSelection))
            return stored.available(hasSecondary: hasSecondaryNode)
        }
        set {
            let selection = newValue.available(hasSecondary: hasSecondaryNode)
            sharedDefaults.set(selection.rawValue, forKey: Keys.nodeSelection)
        }
    }

    private static var hasSecondaryNode: Bool {
        buildDistinctWSSEndpoints(primary: serverWSSURL, secondary: secondaryServerWSSURL).count == 2
    }

    public static func configuredWSSURLs() -> [String] {
        resolvedWSSURLs(primary: serverWSSURL, secondary: secondaryServerWSSURL, selection: nodeSelection)
    }

    public static func resolvedWSSURLs(primary: String, secondary: String, selection: NodeSelection) -> [String] {
        let endpoints = buildDistinctWSSEndpoints(primary: primary, secondary: secondary)
        switch selection.available(hasSecondary: endpoints.count == 2) {
        case .automatic: return endpoints
        case .primary: return buildDistinctWSSEndpoints(primary: primary, secondary: "")
        case .secondary: return [endpoints[1]]
        }
    }

    // Settings displays host:port only. Saving an untouched field must keep its scheme, path and query.
    static func endpointForHostInput(_ input: String, stored: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == compactHostPort(stored) ? stored : normalizeRawWSSEndpoint(trimmed)
    }

    public static func normalizeRawWSSEndpoint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("wss://") || lower.hasPrefix("ws://") {
            guard var components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else {
                return ""
            }
            guard components.path.isEmpty || components.path == "/" else { return trimmed }
            components.path = "/ws"
            if components.query == nil { components.query = "role=ios&format=json" }
            return components.string ?? ""
        }
        let httpsBase = normalizeEnrollServerBaseURL(trimmed)
        if httpsBase.lowercased().hasPrefix("http://") {
            return "ws://" + httpsBase.dropFirst(7) + "/ws?role=ios&format=json"
        }
        guard httpsBase.lowercased().hasPrefix("https://") else { return "" }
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
                if sharedDefaults.string(forKey: Keys.serverRootCAPEM) != kc {
                    sharedDefaults.set(kc, forKey: Keys.serverRootCAPEM)
                }
                return kc
            }
            if let cached = sharedDefaults.string(forKey: Keys.serverRootCAPEM), !cached.isEmpty {
                writeString(account: Keys.serverRootCAPEM, value: cached)
                return cached
            }
            return ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            writeString(account: Keys.serverRootCAPEM, value: trimmed)
            if trimmed.isEmpty {
                sharedDefaults.removeObject(forKey: Keys.serverRootCAPEM)
            } else {
                sharedDefaults.set(trimmed, forKey: Keys.serverRootCAPEM)
            }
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
        sharedDefaults.removeObject(forKey: "tls_diag_ca1")
        return parsePEMCertificates(serverRootCAPEM).compactMap { der in
            SecCertificateCreateWithData(nil, der as CFData)
        }
    }

    /// Formats raw DER certificate bytes into a canonical 64-column X.509 PEM block.
    public static func encodeCertificateDERToPEM(_ der: Data) -> String {
        let b64 = der.base64EncodedString()
        var lines: [String] = ["-----BEGIN CERTIFICATE-----"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let next = b64.index(idx, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<next]))
            idx = next
        }
        lines.append("-----END CERTIFICATE-----")
        return lines.joined(separator: "\n")
    }

    /// Connects to a configured self-hosted node's `/healthz` TLS 1.3 endpoint over `Network.framework` (`NWConnection`)
    /// and extracts its Root CA PEM and SHA-256 fingerprint for one-tap manual TOFU pinning in `GatewaySettingsView`.
    public static func fetchServerRootCAPEM(
        candidates: [String]
    ) async throws -> (pem: String, sha256Hex: String, summary: String) {
        let bases = candidates
            .map { normalizeEnrollServerBaseURL($0) }
            .filter { !$0.isEmpty }
        guard !bases.isEmpty else {
            throw URLError(.badURL)
        }

        var lastError: Error = URLError(.cannotConnectToHost)
        for base in bases {
            do {
                let resp = try await performDirectHTTPRequest(
                    baseURL: base,
                    method: "GET",
                    path: "/healthz",
                    body: nil,
                    trustPolicy: .bootstrapTOFU(expectedFingerprintHex: nil),
                    timeoutSeconds: 6.0
                )
                if (200..<300).contains(resp.statusCode),
                   let der = resp.observedRootDER ?? resp.observedLeafDER {
                    let pem = encodeCertificateDERToPEM(der)
                    let fp = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
                    let cn = resp.observedRootSubject ?? "CellBridge Root CA"
                    return (pem, fp, cn)
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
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

    static func provisionedEndpoints(
        _ bundle: ProvisioningBundle, primary: String, secondary: String
    ) -> (primary: String, secondary: String) {
        let suppliedPrimary = bundle.wssURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextPrimary = suppliedPrimary.isEmpty ? primary : suppliedPrimary
        // A partial credential refresh keeps local addresses. Never send newly paired credentials
        // to the previous gateway's alternate when pairing with a different single-node server.
        func sameServer(_ lhs: String, _ rhs: String) -> Bool {
            let origin = normalizeEnrollServerBaseURL(lhs)
            return !origin.isEmpty && origin.caseInsensitiveCompare(normalizeEnrollServerBaseURL(rhs)) == .orderedSame
        }
        let nextSecondary = bundle.altWSSURL ?? (sameServer(nextPrimary, primary) ? secondary : "")
        // Re-enrolling through the other relay can return the same pair in reverse order.
        // Refresh both URLs, preserving which endpoint an existing fixed preference selects.
        if sameServer(nextPrimary, secondary), sameServer(nextSecondary, primary) {
            return (nextSecondary, nextPrimary)
        }
        return (nextPrimary, nextSecondary)
    }

    public static func applyProvisioningBundle(_ bundle: ProvisioningBundle) {
        let nodes = provisionedEndpoints(bundle, primary: serverWSSURL, secondary: secondaryServerWSSURL)
        if nodes.primary != serverWSSURL || nodes.secondary != secondaryServerWSSURL {
            let selection = nodeSelection
            serverWSSURL = nodes.primary
            secondaryServerWSSURL = nodes.secondary
            nodeSelection = selection
            lastBestWSSEndpoint = ""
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
        sharedDefaults.removeObject(forKey: Keys.nodeSelection)
        nodeRegionLock.withLock { sharedDefaults.removeObject(forKey: Keys.nodeRegions) }
        sharedDefaults.removeObject(forKey: Keys.lastBestWSSEndpoint)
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

        let reqBody: [String: String] = [
            "code": descriptor.code,
            "role": "ios",
            "device_id": deviceID
        ]
        let encodedBody = try JSONSerialization.data(withJSONObject: reqBody)

        var lastError: Error = URLError(.cannotConnectToHost)
        for (idx, base) in candidateBases.enumerated() {
            do {
                let resp = try await performDirectHTTPRequest(
                    baseURL: base,
                    method: "POST",
                    path: "/api/v1/enroll",
                    body: encodedBody,
                    trustPolicy: .bootstrapTOFU(expectedFingerprintHex: descriptor.caFingerprintHex),
                    timeoutSeconds: 10.0
                )
                let rawText = String(data: resp.body, encoding: .utf8) ?? ""
                guard (200..<300).contains(resp.statusCode) else {
                    throw NSError(
                        domain: "CellBridgeEnroll",
                        code: resp.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "配对码校验未通过 (HTTP \(resp.statusCode))"]
                    )
                }
                var bundle = parseProvisioningPayload(rawText)
                guard bundle.hasAnyField else {
                    throw URLError(.cannotParseResponse)
                }
                if let expectedFP = descriptor.caFingerprintHex?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
                   !expectedFP.isEmpty,
                   !resp.didMatchExpectedFP {
                    // Leaf-only TLS chain: verify returned ca_pem matches expectedFP AND signed the observed TLS leaf cert!
                    let caDERs = parsePEMCertificates(bundle.rootCAPEM ?? "")
                    guard let matchedCADER = caDERs.first(where: {
                        SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() == expectedFP
                    }),
                          let caCert = SecCertificateCreateWithData(nil, matchedCADER as CFData),
                          let leafDER = resp.observedLeafDER,
                          let leafCert = SecCertificateCreateWithData(nil, leafDER as CFData) else {
                        throw URLError(.serverCertificateUntrusted)
                    }
                    var verifyTrust: SecTrust?
                    let status = SecTrustCreateWithCertificates([leafCert] as CFArray, SecPolicyCreateBasicX509(), &verifyTrust)
                    guard status == errSecSuccess, let verifyTrust else {
                        throw URLError(.serverCertificateUntrusted)
                    }
                    SecTrustSetAnchorCertificates(verifyTrust, [caCert] as CFArray)
                    SecTrustSetAnchorCertificatesOnly(verifyTrust, true)
                    guard SecTrustEvaluateWithError(verifyTrust, nil) else {
                        throw URLError(.serverCertificateUntrusted)
                    }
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

    /// Probes pure post-TLS-handshake 1-RTT `/healthz` wire latency on a single WebSocket/HTTPS endpoint using
    /// `NWConnection` (`BoringSSL` TLS 1.3), bypassing legacy `CFNetwork` optional-mTLS (`-9802`) handshake aborts.
    public static func probeEndpointPureRTT(
        wssEndpoint: String,
        timeoutSeconds: Double = 4.5
    ) async -> (rttMs: Int, label: String)? {
        let base = normalizeEnrollServerBaseURL(wssEndpoint)
        guard !base.isEmpty else { return nil }
        let anchorDERs = parsePEMCertificates(serverRootCAPEM)
        guard let resp = try? await performDirectHTTPRequest(
            baseURL: base,
            method: "GET",
            path: "/healthz",
            body: nil,
            trustPolicy: .pinnedOrSystem(anchorDERs: anchorDERs),
            timeoutSeconds: timeoutSeconds
        ), (200..<300).contains(resp.statusCode) else {
            return nil
        }

        let hostPort = base
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        let response = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
        let label = regionalSummary(
            healthRegion(for: base, response: response),
            hostPort: hostPort,
            rttMs: resp.wireRttMs
        )
        return (resp.wireRttMs, label)
    }

    public struct HealthNodeProbeReport: Sendable, Identifiable, Equatable {
        public var id: String { baseURL }
        public let baseURL: String
        public let hostPort: String
        public let reachable: Bool
        public let rttMs: Int?
        public let regionTitle: String
        public let peerConnected: Bool
        public let androidOnline: Bool
        public let pushLabel: String
        public let errorMessage: String?
    }

    /// Extracts a concise `host:port` display string from any `wss://` or `https://` endpoint URL.
    public static func compactHostPort(_ raw: String) -> String {
        let norm = normalizeEnrollServerBaseURL(raw)
        guard !norm.isEmpty else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return norm
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }

    /// Computes a short 12-hex-character SHA-256 fingerprint preview of the first PEM certificate in `pem`.
    public static func rootCAFingerprintShort(_ pem: String) -> String? {
        guard let firstDER = parsePEMCertificates(pem).first else { return nil }
        let hex = SHA256.hash(data: firstDER).map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(12))
    }

    /// Concurrently probes all configured regional nodes and returns structured per-node health & latency reports.
    public static func probeServerHealthNodes(
        wssOrBaseURL: String = serverWSSURL,
        secondaryWSSOrBaseURL: String = secondaryServerWSSURL,
        rootCAPEM: String = serverRootCAPEM
    ) async -> [HealthNodeProbeReport] {
        let candidates = buildDistinctWSSEndpoints(primary: wssOrBaseURL, secondary: secondaryWSSOrBaseURL)
        let bases: [String]
        if candidates.isEmpty {
            let single = normalizeEnrollServerBaseURL(wssOrBaseURL)
            bases = single.isEmpty ? [] : [single]
        } else {
            bases = candidates.map { normalizeEnrollServerBaseURL($0) }.filter { !$0.isEmpty }
        }
        guard !bases.isEmpty else { return [] }

        let anchorDERs = parsePEMCertificates(rootCAPEM)
        var indexed: [(Int, HealthNodeProbeReport)] = []
        await withTaskGroup(of: (Int, HealthNodeProbeReport).self) { group in
            for (idx, base) in bases.enumerated() {
                group.addTask {
                    let hostPort = base
                        .replacingOccurrences(of: "https://", with: "")
                        .replacingOccurrences(of: "http://", with: "")
                    do {
                        let resp = try await performDirectHTTPRequest(
                            baseURL: base,
                            method: "GET",
                            path: "/healthz",
                            body: nil,
                            trustPolicy: .pinnedOrSystem(anchorDERs: anchorDERs),
                            timeoutSeconds: 5.5
                        )
                        guard (200..<300).contains(resp.statusCode) else {
                            return (idx, HealthNodeProbeReport(
                                baseURL: base,
                                hostPort: hostPort,
                                reachable: false,
                                rttMs: nil,
                                regionTitle: nodeTitle(for: base),
                                peerConnected: false,
                                androidOnline: false,
                                pushLabel: "",
                                errorMessage: "HTTP \(resp.statusCode)"
                            ))
                        }
                        let response = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
                        let regionTitle = healthRegion(for: base, response: response)?.title ?? hostPort
                        var peerConn = false
                        var androidOn = false
                        var pushLabel = "未启用 APNs"
                        if let obj = response {
                            peerConn = (obj["peer_connected"] as? Bool) == true
                            androidOn = (obj["android_online"] as? Bool) == true
                            let rawPush = (obj["push_mode"] as? String) ?? ""
                            pushLabel = switch rawPush {
                            case "direct_p8": "APNs 直连"
                            case "zero_knowledge_relay": "零知识推送"
                            default: "未启用推送"
                            }
                        }
                        return (idx, HealthNodeProbeReport(
                            baseURL: base,
                            hostPort: hostPort,
                            reachable: true,
                            rttMs: resp.wireRttMs,
                            regionTitle: regionTitle,
                            peerConnected: peerConn,
                            androidOnline: androidOn,
                            pushLabel: pushLabel,
                            errorMessage: nil
                        ))
                    } catch {
                        return (idx, HealthNodeProbeReport(
                            baseURL: base,
                            hostPort: hostPort,
                            reachable: false,
                            rttMs: nil,
                            regionTitle: nodeTitle(for: base),
                            peerConnected: false,
                            androidOnline: false,
                            pushLabel: "",
                            errorMessage: error.localizedDescription
                        ))
                    }
                }
            }
            for await pair in group {
                indexed.append(pair)
            }
        }
        return indexed
            .sorted { lhs, rhs in
                switch (lhs.1.rttMs, rhs.1.rttMs) {
                case let (l?, r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return lhs.0 < rhs.0
                }
            }
            .map(\.1)
    }

    /// Probes `/healthz` on one or more configured self-hosted servers over TLS 1.3 via `Network.framework`
    /// (`NWConnection` + `NWProtocolTLS` BoringSSL, supporting both self-hosted Root CAs and Let's Encrypt)
    /// and returns a diagnostic summary with pure post-handshake 1-RTT latency, regional node identity, and push mode.
    public static func probeServerHealth(
        wssOrBaseURL: String = serverWSSURL,
        secondaryWSSOrBaseURL: String = "",
        rootCAPEM: String = serverRootCAPEM
    ) async throws -> String {
        let candidates = buildDistinctWSSEndpoints(primary: wssOrBaseURL, secondary: secondaryWSSOrBaseURL)
        let bases: [String]
        if candidates.isEmpty {
            let single = normalizeEnrollServerBaseURL(wssOrBaseURL)
            guard !single.isEmpty else { throw URLError(.badURL) }
            bases = [single]
        } else {
            bases = candidates.map { normalizeEnrollServerBaseURL($0) }.filter { !$0.isEmpty }
        }
        guard !bases.isEmpty else {
            throw URLError(.badURL)
        }

        let anchorDERs = parsePEMCertificates(rootCAPEM)
        let anchorCerts = anchorDERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        let hasNonEmptyCAInput = !rootCAPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasNonEmptyCAInput && anchorCerts.isEmpty {
            throw NSError(
                domain: "CellBridgeHealth",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "自建 Root CA PEM 格式无效，请检查 -----BEGIN CERTIFICATE----- 内容"]
            )
        }

        if bases.count == 1 {
            return try await probeSingleBaseHealth(base: bases[0], anchorDERs: anchorDERs).text
        }

        var lines: [(rtt: Int, text: String)] = []
        var errors: [String] = []
        await withTaskGroup(of: (Int, Result<(rtt: Int, text: String), Error>).self) { group in
            for (idx, base) in bases.enumerated() {
                group.addTask {
                    do {
                        let res = try await probeSingleBaseHealth(base: base, anchorDERs: anchorDERs)
                        return (idx, .success(res))
                    } catch {
                        let host = base.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
                        return (idx, .failure(NSError(domain: "Probe", code: idx, userInfo: [NSLocalizedDescriptionKey: "\(host): \(error.localizedDescription)"])))
                    }
                }
            }
            for await (_, res) in group {
                switch res {
                case .success(let item):
                    lines.append(item)
                case .failure(let err):
                    errors.append(err.localizedDescription)
                }
            }
        }
        if lines.isEmpty {
            throw NSError(
                domain: "CellBridgeHealth",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: errors.joined(separator: " | ")]
            )
        }
        lines.sort { $0.rtt < $1.rtt }
        var output = lines.map(\.text)
        for errText in errors {
            output.append("未连通 \(errText)")
        }
        return output.joined(separator: "\n")
    }

    private static func probeSingleBaseHealth(
        base: String,
        anchorDERs: [Data]
    ) async throws -> (rtt: Int, text: String) {
        let resp = try await performDirectHTTPRequest(
            baseURL: base,
            method: "GET",
            path: "/healthz",
            body: nil,
            trustPolicy: .pinnedOrSystem(anchorDERs: anchorDERs),
            timeoutSeconds: 6.0
        )
        guard (200..<300).contains(resp.statusCode) else {
            throw NSError(
                domain: "CellBridgeHealth",
                code: resp.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "服务器响应异常 (HTTP \(resp.statusCode))"]
            )
        }

        let rttMs = resp.wireRttMs
        let hostPort = base
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")

        if let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] {
            let androidOn = (obj["android_online"] as? Bool) == true ? "在线" : "离线"
            let rawPushMode = (obj["push_mode"] as? String) ?? "unknown"
            let pushLabel: String = switch rawPushMode {
            case "zero_knowledge_relay": "零知识中继"
            case "direct_p8": "直连 .p8"
            default: "未启用 APNs"
            }
            let rtcPort = (obj["rtc_udp_port"] as? Int) ?? 3479
            let peerConn = (obj["peer_connected"] as? Bool) == true
            let regionLabel = regionalSummary(
                healthRegion(for: base, response: obj),
                hostPort: hostPort,
                rttMs: rttMs
            )
            let peerTag = peerConn ? " · 双节点已互联" : ""
            return (rttMs, "TLS 1.3 正常 · \(regionLabel)\(peerTag) · 安卓:\(androidOn) · 推送:\(pushLabel) · UDP:\(rtcPort)")
        }
        return (rttMs, "TLS 1.3 正常 · \(hostPort) (\(rttMs)ms)")
    }

    private struct DirectHTTPResponse: Sendable {
        let statusCode: Int
        let body: Data
        let wireRttMs: Int
        let observedLeafDER: Data?
        let observedRootDER: Data?
        let observedRootSubject: String?
        let didMatchExpectedFP: Bool
    }

    private enum DirectTLSTrustPolicy: Sendable {
        case pinnedOrSystem(anchorDERs: [Data])
        case bootstrapTOFU(expectedFingerprintHex: String?)
    }

    private final class DirectTLSProbeState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        var wireStart: ContinuousClock.Instant = .now
        var buffer = Data()
        var observedLeafDER: Data?
        var observedRootDER: Data?
        var observedRootSubject: String?
        var didMatchExpectedFP = false
        var untrustedCertFailure = false

        func recordHandshakeChain(
            leafDER: Data?,
            rootDER: Data?,
            rootSubject: String?,
            matchedFP: Bool,
            untrusted: Bool
        ) {
            lock.lock()
            defer { lock.unlock() }
            self.observedLeafDER = leafDER
            self.observedRootDER = rootDER
            self.observedRootSubject = rootSubject
            self.didMatchExpectedFP = matchedFP
            self.untrustedCertFailure = untrusted
        }

        func claimCompletion() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }
    }

    private static func performDirectHTTPRequest(
        baseURL: String,
        method: String,
        path: String,
        body: Data?,
        trustPolicy: DirectTLSTrustPolicy,
        timeoutSeconds: Double
    ) async throws -> DirectHTTPResponse {
        guard let comps = URLComponents(string: baseURL),
              let rawHost = comps.host, !rawHost.isEmpty else {
            throw URLError(.badURL)
        }
        let isTLS = comps.scheme?.lowercased() != "http"
        let portInt = comps.port ?? (isTLS ? 443 : 80)
        guard (1...65535).contains(portInt),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portInt)) else {
            throw URLError(.badURL)
        }

        let ioQueue = DispatchQueue(label: "com.cellbridge.nw.tlsprobe")
        let state = DirectTLSProbeState()
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.connectionTimeout = max(3, Int(timeoutSeconds.rounded(.up)))

        let params: NWParameters
        if isTLS {
            let tlsOpts = NWProtocolTLS.Options()
            let secOpts = tlsOpts.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
            let isIPv4Literal = rawHost.allSatisfy { $0.isNumber || $0 == "." }
            let isIPv6Literal = rawHost.contains(":")
            if !isIPv4Literal && !isIPv6Literal {
                sec_protocol_options_set_tls_server_name(secOpts, rawHost)
            }
            // Go server sets ClientAuth = VerifyClientCertIfGiven on the shared :8443/:9443 listener so Android mTLS
            // and iOS Ed25519 JWT share one port. Explicitly completing with `nil` in BoringSSL sends a clean empty
            // TLS 1.3 Certificate([]) message instead of triggering CFNetwork's legacy -9802 client-cert abort.
            sec_protocol_options_set_challenge_block(secOpts, { _, complete in
                complete(nil)
            }, ioQueue)

            sec_protocol_options_set_verify_block(secOpts, { _, trustRef, complete in
                let serverTrust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                let chain = (SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate]) ?? []
                let leafDER = chain.first.map { SecCertificateCopyData($0) as Data }
                let rootCert = chain.last ?? chain.first
                let rootDER = rootCert.map { SecCertificateCopyData($0) as Data }
                let rootSubj = rootCert.flatMap { SecCertificateCopySubjectSummary($0) as String? }

                switch trustPolicy {
                case .pinnedOrSystem(let anchorDERs):
                    let anchors = anchorDERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                    if anchors.isEmpty {
                        let ok = SecTrustEvaluateWithError(serverTrust, nil)
                        state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: false, untrusted: !ok)
                        complete(ok)
                        return
                    }
                    SecTrustSetAnchorCertificates(serverTrust, anchors as CFArray)
                    SecTrustSetAnchorCertificatesOnly(serverTrust, true)
                    if SecTrustEvaluateWithError(serverTrust, nil) {
                        state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: true, untrusted: false)
                        complete(true)
                        return
                    }
                    // Also allow public system CAs (e.g. Let's Encrypt) even if an older self-hosted Root CA is still stored.
                    SecTrustSetAnchorCertificatesOnly(serverTrust, false)
                    if SecTrustEvaluateWithError(serverTrust, nil) {
                        state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: false, untrusted: false)
                        complete(true)
                        return
                    }
                    SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
                    SecTrustSetAnchorCertificates(serverTrust, anchors as CFArray)
                    SecTrustSetAnchorCertificatesOnly(serverTrust, true)
                    let okBasic = SecTrustEvaluateWithError(serverTrust, nil)
                    state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: okBasic, untrusted: !okBasic)
                    complete(okBasic)

                case .bootstrapTOFU(let expectedFP):
                    guard !chain.isEmpty else {
                        state.recordHandshakeChain(leafDER: nil, rootDER: nil, rootSubject: nil, matchedFP: false, untrusted: true)
                        complete(false)
                        return
                    }
                    if let expected = expectedFP?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
                       !expected.isEmpty {
                        let matched = chain.contains { cert in
                            let der = SecCertificateCopyData(cert) as Data
                            let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
                            return hex == expected
                        }
                        state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: matched, untrusted: false)
                        complete(true)
                        return
                    }
                    state.recordHandshakeChain(leafDER: leafDER, rootDER: rootDER, rootSubject: rootSubj, matchedFP: false, untrusted: false)
                    complete(true)
                }
            }, ioQueue)
            params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        } else {
            params = NWParameters(tls: nil, tcp: tcpOpts)
        }

        let hostHeader = (isTLS && portInt == 443) || (!isTLS && portInt == 80) ? rawHost : "\(rawHost):\(portInt)"
        var headerLines = [
            "\(method) \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "User-Agent: AirCall-iOS/1.0",
            "Accept: application/json",
            "Cache-Control: no-cache",
            "Connection: close"
        ]
        if let body {
            headerLines.append("Content-Type: application/json")
            headerLines.append("Content-Length: \(body.count)")
        }
        var mutablePayload = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body {
            mutablePayload.append(body)
        }
        let requestPayload = mutablePayload

        let conn = NWConnection(host: NWEndpoint.Host(rawHost), port: nwPort, using: params)

        return try await withCheckedThrowingContinuation { continuation in
            let finishError: @Sendable (Error) -> Void = { err in
                guard state.claimCompletion() else { return }
                conn.cancel()
                if state.untrustedCertFailure {
                    continuation.resume(throwing: NSError(
                        domain: "CellBridgeTLS",
                        code: NSURLErrorServerCertificateUntrusted,
                        userInfo: [NSLocalizedDescriptionKey: "未信任服务器证书：请点击「从服务器获取 CA」、扫码配对或切换为 Let's Encrypt 证书"]
                    ))
                } else {
                    continuation.resume(throwing: err)
                }
            }

            ioQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finishError(URLError(.timedOut))
            }

            @Sendable func receiveLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { chunk, _, isComplete, recvErr in
                    if let chunk, !chunk.isEmpty {
                        state.buffer.append(chunk)
                    }
                    if let parsed = tryParseHTTP11Response(state.buffer, isEOF: isComplete) {
                        guard state.claimCompletion() else { return }
                        let elapsed = state.wireStart.duration(to: ContinuousClock.now)
                        let rttMs = max(1, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                        conn.cancel()
                        continuation.resume(returning: DirectHTTPResponse(
                            statusCode: parsed.statusCode,
                            body: parsed.body,
                            wireRttMs: rttMs,
                            observedLeafDER: state.observedLeafDER,
                            observedRootDER: state.observedRootDER,
                            observedRootSubject: state.observedRootSubject,
                            didMatchExpectedFP: state.didMatchExpectedFP
                        ))
                        return
                    }
                    if let recvErr {
                        finishError(recvErr)
                        return
                    }
                    if isComplete {
                        finishError(URLError(.badServerResponse))
                        return
                    }
                    receiveLoop()
                }
            }

            conn.stateUpdateHandler = { nwState in
                switch nwState {
                case .ready:
                    // At `.ready`, DNS + VPN/proxy tunnel + TCP + BoringSSL TLS 1.3 handshake have fully completed;
                    // start wire clock now to capture pure 1-RTT HTTP round-trip latency!
                    state.wireStart = ContinuousClock.now
                    conn.send(content: requestPayload, completion: .contentProcessed { sendErr in
                        if let sendErr {
                            finishError(sendErr)
                        }
                    })
                    receiveLoop()
                case .failed(let nwErr):
                    finishError(nwErr)
                case .cancelled:
                    finishError(URLError(.cancelled))
                default:
                    break
                }
            }

            conn.start(queue: ioQueue)
        }
    }

    private static func tryParseHTTP11Response(_ raw: Data, isEOF: Bool) -> (statusCode: Int, body: Data)? {
        let sep = Data([13, 10, 13, 10])
        guard let sepRange = raw.range(of: sep),
              let headerText = String(data: raw[..<sepRange.lowerBound], encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let code = Int(parts[1]) else { return nil }

        var contentLength: Int?
        var isChunked = false
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = kv[1].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length", let len = Int(val), len >= 0 {
                contentLength = len
            } else if name == "transfer-encoding", val.contains("chunked") {
                isChunked = true
            }
        }

        let bodySlice = Data(raw[sepRange.upperBound...])
        if isChunked {
            if let decoded = tryDecodeChunkedBody(bodySlice) {
                return (code, decoded)
            }
            return nil
        }
        if let expectedLen = contentLength {
            guard bodySlice.count >= expectedLen else {
                return isEOF ? (code, bodySlice) : nil
            }
            return (code, Data(bodySlice.prefix(expectedLen)))
        }
        return isEOF ? (code, bodySlice) : nil
    }

    private static func tryDecodeChunkedBody(_ slice: Data) -> Data? {
        let crlf = Data([13, 10])
        var out = Data()
        var cursor = slice.startIndex
        while cursor < slice.endIndex {
            guard let lineEnd = slice.range(of: crlf, options: [], in: cursor..<slice.endIndex),
                  let sizeStr = String(data: slice[cursor..<lineEnd.lowerBound], encoding: .ascii)?
                      .split(separator: ";").first?
                      .trimmingCharacters(in: .whitespaces),
                  let chunkSize = Int(sizeStr, radix: 16), chunkSize >= 0 else {
                return nil
            }
            let chunkStart = lineEnd.upperBound
            if chunkSize == 0 {
                return out
            }
            guard slice.distance(from: chunkStart, to: slice.endIndex) >= chunkSize + 2 else {
                return nil
            }
            let chunkEnd = slice.index(chunkStart, offsetBy: chunkSize)
            out.append(slice[chunkStart..<chunkEnd])
            cursor = slice.index(chunkEnd, offsetBy: 2)
        }
        return nil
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
