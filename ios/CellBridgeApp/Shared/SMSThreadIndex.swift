import Foundation

public struct SMSThreadSummary: Identifiable, Hashable, Sendable {
    public var id: String { peerNumber }
    public let peerNumber: String
    public let peerDisplayName: String?
    public let unreadCount: Int
    public let hasInbound: Bool
    public let latestMessage: StoredSMSItem
    public var latestBody: String { latestMessage.body }
    public var latestSimLabel: String { latestMessage.simLabel }
    public var latestSubId: Int32 { latestMessage.subId }
    public var latestTimestampMs: Int64 { latestMessage.timestampMs }
    public var latestOtp: String? { latestMessage.extractedOtp }

    // Search can preview an older SMS without changing the default reply SIM.
    public fileprivate(set) var matchedMessage: StoredSMSItem?
    public var previewMessage: StoredSMSItem { matchedMessage ?? latestMessage }
    public fileprivate(set) var previewBody: String
}

/// Group once per inbox snapshot. Searching walks each conversation newest first,
/// and opening a thread reuses that same chronological message list.
struct SMSThreadIndex {
    private let messagesByPeer: [String: [StoredSMSItem]]
    let threads: [SMSThreadSummary]

    init(messages: [StoredSMSItem], displayName: (String) -> String?) {
        let chronological = messages.sorted { $0.timestampMs < $1.timestampMs }
        let grouped = Dictionary(grouping: chronological) { PhoneNumberNormalizer.normalize($0.peerNumber) }
        messagesByPeer = grouped
        threads = grouped.compactMap { peer, items -> SMSThreadSummary? in
            guard let last = items.last else { return nil }
            return SMSThreadSummary(
                peerNumber: peer,
                peerDisplayName: displayName(peer),
                unreadCount: items.lazy.filter { !$0.isRead && $0.direction == "inbound" }.count,
                hasInbound: items.contains { $0.direction == "inbound" },
                latestMessage: last,
                previewBody: last.body
            )
        }.sorted(by: Self.newestFirst)
    }

    func messages(for peer: String) -> [StoredSMSItem] {
        messagesByPeer[PhoneNumberNormalizer.normalize(peer)] ?? []
    }

    func search(_ query: String, codesOnly: Bool = false) -> [SMSThreadSummary] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard codesOnly || !text.isEmpty else { return threads }
        // Normalizing arbitrary text such as "5G" would match every number containing 5.
        let isNumber = text.contains(where: \.isNumber) &&
            text.allSatisfy { $0.isNumber || $0.isWhitespace || "+-()（）.‑–—".contains($0) }
        let number = isNumber ? PhoneNumberNormalizer.normalize(text) : nil
        return threads.compactMap { thread -> SMSThreadSummary? in
            guard let items = messagesByPeer[thread.peerNumber] else { return nil }
            let peerMatches = text.isEmpty || thread.peerDisplayName?.localizedStandardContains(text) == true ||
                thread.peerNumber.localizedStandardContains(text) ||
                number.map({ thread.peerNumber.contains($0) }) == true
            for message in items.reversed() {
                if codesOnly && message.extractedOtp == nil { continue }
                let range = text.isEmpty ? nil : message.body.localizedStandardRange(of: text)
                guard (codesOnly && peerMatches) || range != nil || message.extractedOtp?.contains(text) == true else { continue }
                var result = thread
                result.matchedMessage = message
                result.previewBody = Self.excerpt(message.body, match: range)
                return result
            }
            if !codesOnly && peerMatches { return thread }
            return nil
        }.sorted(by: Self.newestFirst)
    }

    private static func newestFirst(_ lhs: SMSThreadSummary, _ rhs: SMSThreadSummary) -> Bool {
        let a = lhs.previewMessage.timestampMs
        let b = rhs.previewMessage.timestampMs
        return a == b ? lhs.peerNumber < rhs.peerNumber : a > b
    }

    private static func excerpt(_ body: String, match: Range<String.Index>?) -> String {
        guard let match else { return body }
        let start = body.index(match.lowerBound, offsetBy: -8, limitedBy: body.startIndex) ?? body.startIndex
        let excerpt = body[start...].split(whereSeparator: \.isNewline).joined(separator: " ")
        return start == body.startIndex ? excerpt : "…" + excerpt
    }
}
