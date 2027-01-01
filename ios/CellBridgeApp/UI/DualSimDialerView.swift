import ContactsUI
import SwiftUI
import UIKit

public struct DualSimDialerView: View {
    @Bindable var state: BridgeAppState
    @State private var dialedNumber: String = ""
    @State private var showHistorySheet = false
    @State private var showContactPicker = false

    private let keypadRows: [[(digit: String, sub: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    public var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                gatewayStatusCapsule
                simSelectorBar

                Spacer(minLength: 6)

                VStack(spacing: 4) {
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
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                    dialedNumber.removeAll()
                                }
                            )
                        } else {
                            Button {
                                if let raw = UIPasteboard.general.string {
                                    let filtered = raw.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                                    if !filtered.isEmpty {
                                        dialedNumber = filtered
                                    }
                                }
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("粘贴电话号码")
                        }
                    }
                    if !dialedNumber.isEmpty, let matchedName = state.displayName(for: dialedNumber) {
                        Text(matchedName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.blue)
                    }
                }
                .frame(height: 58)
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
                                .simultaneousGesture(
                                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                        if item.digit == "0" {
                                            if dialedNumber.hasSuffix("0") {
                                                _ = dialedNumber.popLast()
                                            }
                                            dialedNumber.append("+")
                                        }
                                    }
                                )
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
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            showContactPicker = true
                        } label: {
                            Label("通讯录选号", systemImage: "person.crop.circle.badge.plus")
                        }

                        Button {
                            state.selectedTab = .shield
                        } label: {
                            Label("骚扰拦截", systemImage: state.callShieldPolicy.enabled == true ? "checkmark.shield.fill" : "shield")
                        }

                        Button {
                            showHistorySheet = true
                        } label: {
                            Label("通话记录", systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
            }
            .sheet(isPresented: $showContactPicker) {
                SystemContactPhonePicker { pickedNumber in
                    let cleaned = pickedNumber.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                    if !cleaned.isEmpty {
                        dialedNumber = cleaned
                    }
                }
            }
            .sheet(isPresented: $showHistorySheet) {
                CallHistorySheetView(
                    state: state,
                    onSelect: { selectedNumber, subId in
                        dialedNumber = selectedNumber
                        if let subId {
                            state.selectedDialSubID = subId
                        }
                        showHistorySheet = false
                    },
                    onOpenSms: { selectedNumber in
                        showHistorySheet = false
                        state.selectedTab = .sms
                        state.pendingNavigationSmsPeer = PhoneNumberNormalizer.normalize(selectedNumber)
                    }
                )
            }
        }
    }

    private var gatewayStatusCapsule: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.serverConnected && state.androidOnline ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(state.serverConnected && state.androidOnline ? "\(state.gatewayModel) 在线" : (state.serverConnected ? "等待安卓网关上线" : "服务器连接中..."))
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
            if state.serverConnected, !state.activeServerNodeLabel.isEmpty {
                Text("· \(state.activeServerNodeLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: Capsule())
    }

    private var simSelectorBar: some View {
        HStack(spacing: 10) {
            if state.sims.isEmpty {
                ForEach([Int32(1), Int32(2)], id: \.self) { fallbackSub in
                    simPill(
                        title: "SIM\(fallbackSub)",
                        subtitle: "等待安卓网关同步",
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
    let onOpenSms: (String) -> Void

    var body: some View {
        NavigationStack {
            List {
                if state.recentCalls.isEmpty {
                    ContentUnavailableView("暂无通话记录", systemImage: "phone.badge.clock")
                } else {
                    ForEach(state.recentCalls) { item in
                        HStack(spacing: 12) {
                            Button {
                                onSelect(item.remote_number ?? "", item.sub_id)
                            } label: {
                                HStack {
                                    Image(systemName: iconForCall(item))
                                        .foregroundStyle(colorForCall(item))
                                    VStack(alignment: .leading, spacing: 4) {
                                        let num = item.remote_number ?? "未知号码"
                                        let contactName = state.displayName(for: num)
                                        Text(contactName.map { "\($0) (\(num))" } ?? num)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(colorForCall(item) == .red ? .red : .primary)
                                        let durText = BridgeTimestampFormatter.formatCallDuration(
                                            answeredAtMs: item.answered_at_ms?.value ?? 0,
                                            endedAtMs: item.ended_at_ms?.value ?? 0
                                        )
                                        let reasonText = item.isIntercepted
                                            ? "已拦截 · \(item.interceptBadgeLabel)"
                                            : (item.hangup_reason ?? .unspecified).localizedLabel
                                        Text("\(item.sim_label ?? "SIM") · \(durText.map { "通话 \($0)" } ?? reasonText)")
                                            .font(.caption2)
                                            .foregroundStyle(item.isIntercepted ? .orange : .secondary)
                                    }
                                    Spacer()
                                    if let ts = item.started_at_ms?.value, ts > 0 {
                                        Text(BridgeTimestampFormatter.formatListTimestamp(ms: ts))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            if let num = item.remote_number, !num.isEmpty {
                                Button {
                                    onOpenSms(num)
                                } label: {
                                    Image(systemName: "message.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.blue)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("发送短信")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if let num = item.remote_number, !num.isEmpty, num != "未知号码" {
                                Button(role: .destructive) {
                                    state.addToBlacklist(num)
                                } label: {
                                    Label("拉黑", systemImage: "hand.raised.slash.fill")
                                }
                                Button {
                                    state.addToWhitelist(num)
                                } label: {
                                    Label("加白", systemImage: "checkmark.shield.fill")
                                }
                                .tint(.green)
                            }
                        }
                    }
                }
            }
            .navigationTitle("最近通话")
        }
    }

    private func iconForCall(_ item: CallLogEntryWire) -> String {
        if item.isIntercepted {
            return "shield.slash.fill"
        }
        if item.direction == "outbound" {
            return "phone.arrow.up.right"
        }
        if item.answered_at_ms?.value ?? 0 == 0 {
            return "phone.arrow.down.left"
        }
        return "phone.fill.arrow.down.left"
    }

    private func colorForCall(_ item: CallLogEntryWire) -> Color {
        if item.isIntercepted {
            return .orange
        }
        if item.direction == "inbound" && (item.answered_at_ms?.value ?? 0) == 0 {
            return .red
        }
        return .primary
    }
}

struct SystemContactPhonePicker: UIViewControllerRepresentable {
    let onSelectPhone: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectPhone: onSelectPhone)
    }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: CNContactPickerViewController, context: Context) {}

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let onSelectPhone: (String) -> Void

        init(onSelectPhone: @escaping (String) -> Void) {
            self.onSelectPhone = onSelectPhone
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
            if let phone = contactProperty.value as? CNPhoneNumber {
                onSelectPhone(phone.stringValue)
            }
        }
    }
}
