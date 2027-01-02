import SwiftUI

/// Shared by the dialer's recent calls and the shield's history.
struct CallRecordLabel: View {
    let state: BridgeAppState
    let item: CallLogEntryWire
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

    var body: some View {
        let number = item.callableNumber
        let name = number.flatMap { state.displayName(for: $0) }
        let displayNumber = number.map(PhoneNumberDisplay.grouped)
        let isLarge = typeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout(spacing: 5))
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(item.isIntercepted ? Color.orange : missed ? .red : .secondary)
                .frame(width: 24)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityLabel(item.isIntercepted ? "已拦截" : item.direction == "outbound" ? "去电" : "来电")
            VStack(alignment: .leading, spacing: 4) {
                layout {
                    Text(name ?? displayNumber ?? "未知号码")
                        .font(.body.weight(.medium))
                        .foregroundStyle(missed ? Color.red : .primary)
                        .lineLimit(isLarge ? nil : 1)
                        .minimumScaleFactor(isLarge ? 1 : 0.85)
                        .truncationMode(.middle)
                    if !isLarge { Spacer(minLength: 0) }
                    if let ms = item.started_at_ms?.value, ms > 0 {
                        Text(BridgeTimestampFormatter.formatListTimestamp(ms: ms))
                            .font(.caption).foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                }
                if name != nil, let displayNumber {
                    Text(displayNumber).font(.subheadline).foregroundStyle(.secondary)
                }
                layout {
                    HStack(spacing: 5) {
                        SIMSlotBadge(slot: Int(item.historySlot(in: state.sims)) + 1)
                        Text(item.historyCarrier(in: state.sims)).lineLimit(1)
                    }
                    if !isLarge { Text("·").accessibilityHidden(true) }
                    Text(reason).lineLimit(isLarge ? nil : 1).layoutPriority(1)
                    if let number, let region = PhoneRegion.label(for: number) {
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
