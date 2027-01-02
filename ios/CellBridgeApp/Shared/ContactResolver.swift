import Foundation
#if canImport(Contacts)
import Contacts
#endif

/// Thread-safe, zero-latency phone-number-to-contact-name resolver backed by `CNContactStore`.
/// Never blocks PushKit synchronous incoming-call reporting turns.
public final class ContactResolver: @unchecked Sendable {
    public static let shared = ContactResolver()

    private let lock = NSLock()
    private var nameByNormalizedNumber: [String: String] = [:]
    private var identifiersByNumber: [String: Set<String>] = [:]
    private var hasIndexed = false
    private var indexingInFlight = false
    public var onContactsUpdated: (@Sendable () -> Void)?

    public init() {
        #if canImport(Contacts)
        NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.global(qos: .utility).async {
                self.reloadIndexNow()
            }
        }
        #endif
    }

    /// Injects custom mappings (also useful for deterministic unit tests).
    public func registerCustomMappings(_ mappings: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        for (rawNum, name) in mappings {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            for key in Self.lookupKeys(for: rawNum) {
                nameByNormalizedNumber[key] = trimmedName
            }
        }
        hasIndexed = true
    }

    /// Requests Contacts authorization (if undetermined) and builds the in-memory phone index asynchronously.
    public func requestAccessAndReload(completion: (@Sendable () -> Void)? = nil) {
        #if canImport(Contacts)
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if Self.isAuthorizedStatus(status) {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.reloadIndexNow()
                completion?()
            }
            return
        }
        if status == .notDetermined {
            let store = CNContactStore()
            store.requestAccess(for: .contacts) { [weak self] granted, _ in
                if granted {
                    self?.reloadIndexNow()
                }
                completion?()
            }
            return
        }
        #endif
        completion?()
    }

    public func reloadIndexNow() {
        #if canImport(Contacts)
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard Self.isAuthorizedStatus(status) else {
            lock.lock()
            let changed = !nameByNormalizedNumber.isEmpty
            nameByNormalizedNumber.removeAll()
            identifiersByNumber.removeAll()
            hasIndexed = false
            indexingInFlight = false
            let cb = onContactsUpdated
            lock.unlock()
            if changed { cb?() }
            return
        }

        let store = CNContactStore()
        let keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor
        ]
        let req = CNContactFetchRequest(keysToFetch: keys)
        var built: [String: String] = [:]
        var identifiers: [String: Set<String>] = [:]

        try? store.enumerateContacts(with: req) { contact, _ in
            let formatted = CNContactFormatter.string(from: contact, style: .fullName)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = "\(contact.familyName)\(contact.givenName)".trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (formatted?.isEmpty == false) ? formatted! : fallback
            guard !displayName.isEmpty else { return }

            for labeled in contact.phoneNumbers {
                for key in Self.lookupKeys(for: labeled.value.stringValue) {
                    built[key] = displayName
                    identifiers[key, default: []].insert(contact.identifier)
                }
            }
        }

        lock.lock()
        nameByNormalizedNumber = built
        identifiersByNumber = identifiers
        hasIndexed = true
        indexingInFlight = false
        let cb = onContactsUpdated
        lock.unlock()
        cb?()
        #endif
    }

    /// Only candidate IDs. The editor must revalidate the full phone number
    /// against the current unified contacts before displaying personal data.
    func contactIdentifiers(for number: String) -> [String] {
        let keys = Self.lookupKeys(for: number)
        lock.lock()
        defer { lock.unlock() }
        var matches = Set<String>()
        for key in keys {
            if let ids = identifiersByNumber[key] { matches.formUnion(ids) }
        }
        return Array(matches)
    }

    /// Non-blocking synchronous lookup safe for UI rendering and PushKit callbacks.
    public func displayName(for rawNumber: String) -> String? {
        let keys = Self.lookupKeys(for: rawNumber)
        guard !keys.isEmpty else { return nil }

        lock.lock()
        for k in keys {
            if let hit = nameByNormalizedNumber[k] {
                lock.unlock()
                return hit
            }
        }
        let shouldScheduleLazyLoad = !hasIndexed && !indexingInFlight
        if shouldScheduleLazyLoad {
            indexingInFlight = true
        }
        lock.unlock()

        #if canImport(Contacts)
        if shouldScheduleLazyLoad {
            if Self.isAuthorizedStatus(CNContactStore.authorizationStatus(for: .contacts)) {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.reloadIndexNow()
                }
            } else {
                lock.lock()
                indexingInFlight = false
                lock.unlock()
            }
        }
        #endif
        return nil
    }

    public static func lookupKeys(for rawNumber: String) -> [String] {
        let keys = PhoneNumberNormalizer.matchKeys(for: rawNumber)
        // +86 and 0086 have already been normalized. Other international
        // numbers must not overwrite a local contact sharing the last digits.
        if let full = keys.first, full.hasPrefix("+") || full.hasPrefix("00") {
            return [full]
        }
        return keys
    }

    /// Suggests a matching contact `(number, name)` when the user types >= 3 digits on the dialer keypad.
    public func suggestContact(matchingDigits rawDigits: String) -> (number: String, name: String)? {
        let digitsOnly = rawDigits.filter { $0.isNumber || $0 == "+" }
        let pureDigits = digitsOnly.filter(\.isNumber)
        guard pureDigits.count >= 3 else { return nil }

        lock.lock()
        let snapshot = nameByNormalizedNumber
        lock.unlock()
        if snapshot.isEmpty { return nil }

        var bestMatch: (number: String, name: String)?
        for (normNum, name) in snapshot {
            let candDigits = normNum.filter(\.isNumber)
            guard candDigits.count > pureDigits.count else { continue }
            if normNum.hasPrefix(digitsOnly) || candDigits.hasPrefix(pureDigits) {
                if let cur = bestMatch {
                    // Prefer +86 / full canonical format or shorter exact mobile match
                    if normNum.count < cur.number.count {
                        bestMatch = (normNum, name)
                    }
                } else {
                    bestMatch = (normNum, name)
                }
            } else if bestMatch == nil && candDigits.hasSuffix(pureDigits) && pureDigits.count >= 4 {
                bestMatch = (normNum, name)
            }
        }
        return bestMatch
    }

    /// Returns privacy-preserving 16-hex-char SHA-256 contact tokens for Call Shield stranger filtering.
    public func allIndexedContactHashes(limit: Int = 5000) -> [String] {
        lock.lock()
        let keys = Array(nameByNormalizedNumber.keys)
        lock.unlock()
        if keys.isEmpty { return [] }
        var seen = Set<String>()
        var out: [String] = []
        for k in keys {
            for h in PhoneNumberNormalizer.contactHashes(for: k) where seen.insert(h).inserted {
                out.append(h)
                if out.count >= limit {
                    return out
                }
            }
        }
        return out
    }

    #if canImport(Contacts)
    private static func isAuthorizedStatus(_ status: CNAuthorizationStatus) -> Bool {
        if status == .authorized {
            return true
        }
        if #available(iOS 18.0, macOS 15.0, *) {
            #if os(iOS)
            if status == .limited {
                return true
            }
            #endif
        }
        return false
    }
    #endif
}
