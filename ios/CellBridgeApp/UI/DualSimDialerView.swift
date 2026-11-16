import SwiftUI

public struct DualSimDialerView: View {
    @Bindable var state: BridgeAppState
    @State private var dialedNumber: String = ""
    @State private var showHistorySheet = false

    private let keypadRows: [[(digit: String, sub: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    public var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                simSelectorBar

                Spacer(minLength: 6)

                HStack {
                    Text(dialedNumber.isEmpty ? "输入电话号码" : dialedNumber)
                        .font(.system(size: dialedNumber.isEmpty ? 22 : 34, weight: .medium, design: .rounded))
                        .foregroundStyle(dialedNumber.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    if !dialedNumber.isEmpty {
                        Button {
                            _ = dialedNumber.popLast()
                        } label: {
                            Image(systemName: "delete.left.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 46)
                .padding(.horizontal, 24)

                VStack(spacing: 14) {
                    ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                        HStack(spacing: 24) {
                            ForEach(keypadRows[rowIdx], id: \.digit) { item in
                                Button {
                                    dialedNumber.append(item.digit)
                                } label: {
                                    VStack(spacing: 1) {
                                        Text(item.digit)
                                            .font(.system(size: 28, weight: .regular, design: .rounded))
                                        if !item.sub.isEmpty {
                                            Text(item.sub)
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 74, height: 74)
                                    .background(Color(.secondarySystemBackground), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Button {
                    guard !dialedNumber.isEmpty else { return }
                    let target = dialedNumber
                    state.placeCall(to: target, subID: state.selectedDialSubID)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "phone.fill")
                        Text("呼叫")
                            .fontWeight(.semibold)
                    }
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 170, height: 58)
                    .background(dialedNumber.isEmpty ? Color.green.opacity(0.45) : Color.green, in: Capsule())
                }
                .disabled(dialedNumber.isEmpty)
                .padding(.top, 6)

                Spacer()
            }
            .padding(.top, 8)
            .navigationTitle("双卡拨号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(state.serverConnected && state.androidOnline ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(state.androidOnline ? "PHB110 在线" : "网关待连接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showHistorySheet = true
                    } label: {
                        Label("通话记录", systemImage: "clock.arrow.circlepath")
                    }
                }
            }
            .sheet(isPresented: $showHistorySheet) {
                CallHistorySheetView(state: state) { selectedNumber, subId in
                    dialedNumber = selectedNumber
                    if let subId {
                        state.selectedDialSubID = subId
                    }
                    showHistorySheet = false
                }
            }
        }
    }

    private var simSelectorBar: some View {
        HStack(spacing: 10) {
            if state.sims.isEmpty {
                ForEach([Int32(1), Int32(2)], id: \.self) { fallbackSub in
                    simPill(
                        title: "SIM\(fallbackSub)",
                        subtitle: "等待一加 11 同步",
                        selected: state.selectedDialSubID == fallbackSub
                    ) {
                        state.selectedDialSubID = fallbackSub
                    }
                }
            } else {
                ForEach(state.sims) { sim in
                    let subText = "\(sim.network_type ?? "5G") · \(sim.signal_dbm ?? -90)dBm"
                    simPill(
                        title: sim.displayLabel,
                        subtitle: subText,
                        selected: state.selectedDialSubID == sim.sub_id
                    ) {
                        state.selectedDialSubID = sim.sub_id
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func simPill(title: String, subtitle: String, selected: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: "simcard.fill")
                        .font(.caption)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(selected ? Color.accentColor : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

private struct CallHistorySheetView: View {
    let state: BridgeAppState
    let onSelect: (String, Int32?) -> Void

    var body: some View {
        NavigationStack {
            List {
                if state.recentCalls.isEmpty {
                    ContentUnavailableView("暂无通话记录", systemImage: "phone.badge.clock")
                } else {
                    ForEach(state.recentCalls) { item in
                        Button {
                            onSelect(item.remote_number ?? "", item.sub_id)
                        } label: {
                            HStack {
                                Image(systemName: iconForCall(item))
                                    .foregroundStyle(colorForCall(item))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.remote_number ?? "未知号码")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(colorForCall(item) == .red ? .red : .primary)
                                    Text("\(item.sim_label ?? "SIM") · \(item.hangup_reason?.rawValue ?? "")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let ts = item.started_at_ms?.value, ts > 0 {
                                    Text(Date(timeIntervalSince1970: Double(ts) / 1000.0), style: .time)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("最近通话")
        }
    }

    private func iconForCall(_ item: CallLogEntryWire) -> String {
        if item.direction == "outbound" {
            return "phone.arrow.up.right"
        }
        if item.answered_at_ms?.value ?? 0 == 0 {
            return "phone.arrow.down.left"
        }
        return "phone.fill.arrow.down.left"
    }

    private func colorForCall(_ item: CallLogEntryWire) -> Color {
        if item.direction == "inbound" && (item.answered_at_ms?.value ?? 0) == 0 {
            return .red
        }
        return .primary
    }
}
