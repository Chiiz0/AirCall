import SwiftUI

/// Shared by the dialer's recent calls and the shield's history.
struct CallRecordLabel: View {
    let state: BridgeAppState
    let item: CallLogEntryWire
    var isRecent = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var missed: Bool {
        !item.isIntercepted && item.direction == "inbound" && (item.answered_at_ms?.value ?? 0) == 0
    }

    private var icon: String {
        if item.isIntercepted { return "shield.slash.fill" }
        return item.direction == "outbound" ? "phone.arrow.up.right" : "phone.arrow.down.left"
    }

    private var reason: String {
        if item.isIntercepted { return item.interceptBadgeLabel }
        if let duration = BridgeTimestampFormatter.formatCallDuration(
            answeredAtMs: item.answered_at_ms?.value ?? 0, endedAtMs: item.ended_at_ms?.value ?? 0
        ) { return duration }
        return (item.hangup_reason ?? .unspecified).localizedLabel
    }

    private var direction: some View {
        Image(systemName: icon)
            .font(isRecent ? .caption.weight(.semibold) : .body.weight(.medium))
            .foregroundStyle(item.isIntercepted ? Color.orange : missed ? .red : .secondary)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityLabel(item.isIntercepted ? "已拦截" : item.direction == "outbound" ? "去电" : "来电")
    }

    var body: some View {
        let number = item.callableNumber
        let name = number.flatMap { state.displayName(for: $0) }
        let peer = PhonePeerDisplay(number ?? "未知号码", name: name)
        let isLarge = typeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout(spacing: 5))
        HStack(spacing: isRecent ? 12 : 10) {
            if !isRecent {
                direction.frame(width: 24)
            } else if !isLarge {
                ContactAvatar(name: peer.name, size: 48)
            }
            VStack(alignment: .leading, spacing: 4) {
                layout {
                    Text(peer.title)
                        .font(isRecent ? .headline : .body.weight(.medium))
                        .foregroundStyle(missed ? Color.red : .primary)
                        .lineLimit(isLarge ? nil : 1)
                        .minimumScaleFactor(isLarge ? 1 : 0.85)
                        .truncationMode(peer.name == nil ? .middle : .tail)
                    if !isLarge { Spacer(minLength: 0) }
                    if let ms = item.started_at_ms?.value, ms > 0 {
                        Text(BridgeTimestampFormatter.formatListTimestamp(ms: ms))
                            .font(.caption).foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                }
                if isRecent, let region = peer.region {
                    SMSPeerMetadata(primary: nil, region: region)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !isRecent, peer.name != nil {
                    Text(peer.number).font(.subheadline).foregroundStyle(.secondary)
                }
                layout {
                    HStack(spacing: 5) {
                        if isRecent { direction }
                        if let slot = item.historySlot(in: state.sims) { SIMSlotBadge(slot: Int(slot) + 1) }
                        Text(item.historyCarrier(in: state.sims)).lineLimit(1)
                    }
                    if !isLarge { Text("·").accessibilityHidden(true) }
                    Text(reason).lineLimit(isLarge ? nil : 1).layoutPriority(1)
                    if !isRecent, let number, let region = PhoneRegion.label(for: number) {
                        Text(region)
                            .lineLimit(isLarge ? nil : 1)
                            .minimumScaleFactor(0.8)
                            .layoutPriority(-1)
                            .accessibilityLabel("号码归属地 \(region)")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
