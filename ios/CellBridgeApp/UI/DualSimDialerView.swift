import AudioToolbox
import ContactsUI
import SwiftUI
import UIKit

/// Low-latency native iOS dialer haptics & system DTMF sound engine.
/// Uses `AudioServicesPlaySystemSound` (1200..1211) so keypad tones automatically respect the physical
/// Ring/Silent mode and never disturb `RTCAudioSession`'s manual CallKit/LiveCommunicationKit audio lock.
@MainActor
public final class DialerFeedbackEngine {
    public static let shared = DialerFeedbackEngine()

    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    private let selectionGen = UISelectionFeedbackGenerator()

    private init() {
        prepareAll()
    }

    public func prepareAll() {
        lightImpact.prepare()
        mediumImpact.prepare()
        rigidImpact.prepare()
        selectionGen.prepare()
    }

    public func playKeypadPress(_ key: String, playTone: Bool = true) {
        lightImpact.impactOccurred(intensity: 0.85)
        lightImpact.prepare()
        guard playTone else { return }
        if let soundID = Self.dtmfSystemSoundID(for: key) {
            AudioServicesPlaySystemSound(soundID)
        }
    }

    public func playPlusUpgrade() {
        mediumImpact.impactOccurred(intensity: 0.95)
        mediumImpact.prepare()
    }

    public func playBackspaceTick(isRepeat: Bool = false) {
        if isRepeat {
            softImpact.impactOccurred(intensity: 0.65)
            softImpact.prepare()
        } else {
            rigidImpact.impactOccurred(intensity: 0.75)
            rigidImpact.prepare()
        }
    }

    public func playSelectionTick() {
        selectionGen.selectionChanged()
        selectionGen.prepare()
    }

    public func playCallAction() {
        mediumImpact.impactOccurred(intensity: 1.0)
        mediumImpact.prepare()
    }

    private static func dtmfSystemSoundID(for key: String) -> SystemSoundID? {
        switch key {
        case "0": 1200
        case "1": 1201
        case "2": 1202
        case "3": 1203
        case "4": 1204
        case "5": 1205
        case "6": 1206
        case "7": 1207
        case "8": 1208
        case "9": 1209
        case "*": 1210
        case "#": 1211
        default: nil
        }
    }
}

/// Slot numbers are one-based for display. Never use them as subscription IDs.
struct SIMSlotBadge: View {
    let slot: Int
    var selected = false
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 16

    var body: some View {
        Text("\(slot)")
            .font(.system(size: size * 0.68, weight: .bold, design: .rounded))
            .frame(minWidth: size, minHeight: size)
            .background(selected ? Color.white : Color.primary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.82))
            .fixedSize()
            .accessibilityLabel("SIM 卡 \(slot)")
    }
}

public struct DualSimDialerView: View {
    @Bindable var state: BridgeAppState
    @State private var dialedNumber: String = ""
    @State private var showHistorySheet = false
    @State private var showContactPicker = false
    @State private var suppressedZeroTap = false
    @State private var backspaceTimer: Timer?
    @AppStorage("aircall_last_viewed_call_history_ms") private var lastViewedCallHistoryMs: Double = 0

    private let keypadRows: [[(digit: String, sub: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    private var lastOutboundNumber: String? {
        state.recentCalls.first(where: {
            $0.direction == "outbound" && !($0.remote_number ?? "").isEmpty
        })?.remote_number
    }

    private var unreadMissedCallCount: Int {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let cutoffMs = max(Int64(lastViewedCallHistoryMs), nowMs - 24 * 3600 * 1000)
        return state.recentCalls.filter {
            $0.direction == "inbound"
                && !$0.isIntercepted
                && ($0.answered_at_ms?.value ?? 0) == 0
                && (($0.started_at_ms?.value ?? 0) > cutoffMs)
        }.count
    }

    private func markCallHistoryViewedNow() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let maxLogMs = state.recentCalls.compactMap { $0.started_at_ms?.value }.max() ?? 0
        lastViewedCallHistoryMs = Double(max(nowMs, maxLogMs))
    }

    public var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let keySize = min(88.0, max(75.0, floor((geo.size.width - 92.0) / 3.0)))
                let colSpacing = min(28.0, max(18.0, floor((geo.size.width - keySize * 3.0) / 4.1)))
                let rowSpacing = min(17.0, max(11.0, floor(geo.size.height * 0.021)))

                VStack(spacing: 0) {
                    compactSimAndGatewayBar
                        .padding(.top, 4)

                    Spacer(minLength: 10)

                    numberDisplayHeader
                        .padding(.horizontal, 24)

                    Spacer(minLength: 14)

                    // Native 4x3 Numeric Keypad Grid
                    VStack(spacing: rowSpacing) {
                        ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                            HStack(spacing: colSpacing) {
                                ForEach(keypadRows[rowIdx], id: \.digit) { item in
                                    keypadButton(item: item, size: keySize)
                                }
                            }
                        }

                        // Native 3-Column Bottom Action Row (aligned strictly under *, 0, #)
                        HStack(spacing: colSpacing) {
                            leadingUtilityButton(size: keySize)
                            nativeCallButton(size: keySize)
                            trailingBackspaceButton(size: keySize)
                        }
                        .padding(.top, 2)
                    }

                    Spacer(minLength: 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("拨号键盘")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                DialerFeedbackEngine.shared.prepareAll()
            }
            .onDisappear {
                stopBackspaceTimer()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        Button {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            showContactPicker = true
                        } label: {
                            Image(systemName: "person.crop.circle.badge.plus")
                        }
                        .accessibilityLabel("通讯录选号")

                        Button {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            markCallHistoryViewedNow()
                            showHistorySheet = true
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "clock.arrow.circlepath")
                                if unreadMissedCallCount > 0 {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 3, y: -2)
                                }
                            }
                        }
                        .accessibilityLabel("最近通话")
                    }
                }
            }
            .sheet(isPresented: $showContactPicker) {
                SystemContactPhonePicker { pickedNumber in
                    let cleaned = pickedNumber.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                    if !cleaned.isEmpty {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        dialedNumber = cleaned
                    }
                }
            }
            .sheet(isPresented: $showHistorySheet) {
                CallHistorySheetView(
                    state: state,
                    onSelect: { selectedNumber, subId in
                        DialerFeedbackEngine.shared.playSelectionTick()
                        dialedNumber = selectedNumber
                        if let subId {
                            state.selectedDialSubID = subId
                        }
                        showHistorySheet = false
                    },
                    onOpenSms: { selectedNumber, subID in
                        showHistorySheet = false
                        state.openSMS(to: selectedNumber, subID: subID)
                    }
                )
                .onAppear {
                    markCallHistoryViewedNow()
                }
            }
        }
    }

    // MARK: - Top Dual-SIM & Live Gateway Capsule

    private var compactSimAndGatewayBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.serverConnected && state.androidOnline ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(state.serverConnected && state.androidOnline
                     ? "\(state.gatewayModel) 在线"
                     : (state.serverConnected ? "等待网关上线" : "正在连接服务器..."))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                if state.serverConnected, let rtt = state.signalingRttMs {
                    Text("· \(rtt)ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 6) {
                if state.sims.isEmpty {
                    ForEach([Int32(1), Int32(2)], id: \.self) { fallbackSub in
                        compactSimPill(
                            slotNumber: Int(fallbackSub),
                            carrierTitle: "待同步",
                            signal: .unknown,
                            selected: state.selectedDialSubID == fallbackSub
                        ) {
                            guard state.selectedDialSubID != fallbackSub else { return }
                            DialerFeedbackEngine.shared.playSelectionTick()
                            withAnimation(.snappy(duration: 0.2)) {
                                state.selectedDialSubID = fallbackSub
                            }
                        }
                    }
                } else {
                    ForEach(Array(state.sims.enumerated()), id: \.element.id) { idx, sim in
                        let slotNum = Int((sim.slot_index ?? Int32(idx)) + 1)
                        let carrierOnly = (sim.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                            $0.isEmpty ? nil : $0
                        } ?? "卡\(slotNum)"
                        compactSimPill(
                            slotNumber: slotNum,
                            carrierTitle: SimCardStatusWire.compactCarrierName(carrierOnly),
                            signal: sim.signal,
                            selected: state.selectedDialSubID == sim.sub_id
                        ) {
                            guard state.selectedDialSubID != sim.sub_id else { return }
                            DialerFeedbackEngine.shared.playSelectionTick()
                            withAnimation(.snappy(duration: 0.2)) {
                                state.selectedDialSubID = sim.sub_id
                            }
                        }
                    }
                }
            }
            .padding(4)
            .background(Color(.secondarySystemBackground), in: Capsule())
            .padding(.horizontal, 14)
        }
    }

    private func compactSimPill(
        slotNumber: Int,
        carrierTitle: String,
        signal: SimCardStatusWire.Signal,
        selected: Bool,
        onTap: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                SIMSlotBadge(slot: slotNumber, selected: selected)

                Text(carrierTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.76)

                SIMSignalIndicator(signal: signal)
                    .font(.caption.weight(.medium))
                    .frame(width: 18)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                selected ? Color.accentColor : Color.clear,
                in: Capsule()
            )
            .foregroundStyle(selected ? Color.white : Color.primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Native Number Display & Contact Live Match

    private var numberDisplayHeader: some View {
        VStack(spacing: 6) {
            ZStack {
                if dialedNumber.isEmpty {
                    Text(" ")
                        .font(.system(size: 40, weight: .regular))
                } else {
                    Text(Self.formatDialedDisplay(dialedNumber))
                        .font(.system(size: 40, weight: .regular, design: .default))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.52)
                        .contentTransition(.numericText())
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .contentShape(Rectangle())
            .contextMenu {
                Button {
                    if let clip = UIPasteboard.general.string {
                        let filtered = clip.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                        if !filtered.isEmpty {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            dialedNumber = filtered
                        }
                    }
                } label: {
                    Label("粘贴号码", systemImage: "doc.on.clipboard")
                }
                if !dialedNumber.isEmpty {
                    Button {
                        UIPasteboard.general.string = dialedNumber
                        DialerFeedbackEngine.shared.playSelectionTick()
                    } label: {
                        Label("拷贝号码", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        DialerFeedbackEngine.shared.playBackspaceTick()
                        dialedNumber.removeAll()
                    } label: {
                        Label("清空输入", systemImage: "trash")
                    }
                }
            }

            // Subtitle slot: Exact Contact Name -> Prefix Contact Suggestion -> Recent Call Suggestion -> Add/Paste hint
            Group {
                if !dialedNumber.isEmpty, let exactName = state.displayName(for: dialedNumber) {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.caption)
                        Text(exactName)
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.blue)
                } else if !dialedNumber.isEmpty, let suggestion = suggestedMatch(for: dialedNumber) {
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        dialedNumber = suggestion.number
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "person.crop.circle.badge.checkmark")
                                .font(.caption2)
                            Text("\(suggestion.name) · \(Self.formatDialedDisplay(suggestion.number))")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(" ")
                        .font(.subheadline)
                }
            }
            .frame(height: 24)
        }
    }

    private func suggestedMatch(for raw: String) -> (number: String, name: String)? {
        if let contactHit = ContactResolver.shared.suggestContact(matchingDigits: raw) {
            return contactHit
        }
        let pure = raw.filter(\.isNumber)
        guard pure.count >= 3 else { return nil }
        for item in state.recentCalls where !item.isIntercepted {
            guard let num = item.remote_number, !num.isEmpty else { continue }
            let candPure = num.filter(\.isNumber)
            guard candPure.count > pure.count, candPure.hasPrefix(pure) || num.hasPrefix(raw) else { continue }
            let label = state.displayName(for: num) ?? "最近通话"
            return (num, label)
        }
        return nil
    }

    // MARK: - Native Circular Keypad Buttons

    private func keypadButton(item: (digit: String, sub: String), size: CGFloat) -> some View {
        Button {
            if item.digit == "0" && suppressedZeroTap {
                suppressedZeroTap = false
                return
            }
            DialerFeedbackEngine.shared.playKeypadPress(item.digit)
            dialedNumber.append(item.digit)
        } label: {
            VStack(spacing: item.digit == "*" || item.digit == "#" ? 0 : -1) {
                if item.digit == "*" {
                    Text("∗")
                        .font(.system(size: 38, weight: .regular))
                        .offset(y: 2)
                } else if item.digit == "#" {
                    Text("#")
                        .font(.system(size: 31, weight: .regular))
                } else {
                    Text(item.digit)
                        .font(.system(size: 37, weight: .regular))
                    // Keep uniform vertical baseline across row 1 ("1" has no letters while "2"/"3" do)
                    Text(item.sub.isEmpty ? " " : item.sub)
                        .font(.system(size: 10.5, weight: .bold))
                        .tracking(2.0)
                        .foregroundStyle(.primary.opacity(0.68))
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(NativeKeypadCircleStyle())
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.42).onEnded { _ in
                if item.digit == "0" {
                    suppressedZeroTap = true
                    DialerFeedbackEngine.shared.playPlusUpgrade()
                    dialedNumber.append("+")
                }
            }
        )
    }

    private func leadingUtilityButton(size: CGFloat) -> some View {
        Group {
            if !dialedNumber.isEmpty {
                Button {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    state.openSMS(to: dialedNumber, subID: state.sims.isEmpty ? nil : state.selectedDialSubID)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "message.fill")
                            .font(.system(size: 20, weight: .medium))
                        Text("发短信")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .contentShape(Circle())
                }
                .buttonStyle(NativeSubtleActionStyle())
                .disabled(SMSRouting.recipient(dialedNumber) == nil)
                .transition(.scale.combined(with: .opacity))
            } else {
                Button {
                    if let raw = UIPasteboard.general.string {
                        let filtered = raw.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                        if !filtered.isEmpty {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            dialedNumber = filtered
                            return
                        }
                    }
                    DialerFeedbackEngine.shared.playSelectionTick()
                    showContactPicker = true
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 19, weight: .medium))
                        Text("粘贴")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.secondary.opacity(0.8))
                    .frame(width: size, height: size)
                    .contentShape(Circle())
                }
                .buttonStyle(NativeSubtleActionStyle())
            }
        }
        .animation(.easeInOut(duration: 0.16), value: dialedNumber.isEmpty)
    }

    private func nativeCallButton(size: CGFloat) -> some View {
        Button {
            if dialedNumber.isEmpty {
                // Match Apple native Phone keypad: tapping Call when empty populates last dialed number!
                if let last = lastOutboundNumber, !last.isEmpty {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    dialedNumber = last
                } else {
                    DialerFeedbackEngine.shared.playBackspaceTick()
                }
                return
            }
            DialerFeedbackEngine.shared.playCallAction()
            let target = dialedNumber
            state.placeCall(to: target, subID: state.selectedDialSubID)
        } label: {
            Image(systemName: "phone.fill")
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(NativeGreenCallCircleStyle())
        .accessibilityLabel(dialedNumber.isEmpty ? "重拨上次号码" : "呼叫 \(dialedNumber)")
    }

    private func trailingBackspaceButton(size: CGFloat) -> some View {
        Group {
            if !dialedNumber.isEmpty {
                Button {
                    guard !dialedNumber.isEmpty else { return }
                    DialerFeedbackEngine.shared.playBackspaceTick(isRepeat: false)
                    _ = dialedNumber.popLast()
                } label: {
                    Image(systemName: "delete.left.fill")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.75))
                        .frame(width: size, height: size)
                        .contentShape(Circle())
                }
                .buttonStyle(NativeSubtleActionStyle())
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.38)
                        .onEnded { _ in
                            startContinuousBackspace()
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { _ in
                            stopBackspaceTimer()
                        }
                )
                .transition(.scale.combined(with: .opacity))
            } else {
                Color.clear
                    .frame(width: size, height: size)
            }
        }
        .animation(.easeInOut(duration: 0.14), value: dialedNumber.isEmpty)
    }

    private func startContinuousBackspace() {
        stopBackspaceTimer()
        guard !dialedNumber.isEmpty else { return }
        DialerFeedbackEngine.shared.playBackspaceTick(isRepeat: true)
        _ = dialedNumber.popLast()
        backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.085, repeats: true) { _ in
            Task { @MainActor in
                if dialedNumber.isEmpty {
                    stopBackspaceTimer()
                } else {
                    DialerFeedbackEngine.shared.playBackspaceTick(isRepeat: true)
                    _ = dialedNumber.popLast()
                }
            }
        }
    }

    private func stopBackspaceTimer() {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
    }

    // MARK: - Smart Native Phone Number Formatting

    public static func formatDialedDisplay(_ raw: String) -> String {
        // Do not group USSD / DTMF service codes containing * or #
        if raw.contains("*") || raw.contains("#") {
            return raw
        }
        if raw.hasPrefix("+86") {
            let rest = String(raw.dropFirst(3)).filter(\.isNumber)
            if rest.isEmpty { return "+86" }
            return "+86 " + formatChineseNationalDigits(rest)
        }
        if raw.hasPrefix("+1") {
            let rest = String(raw.dropFirst(2)).filter(\.isNumber)
            if rest.isEmpty { return "+1" }
            if rest.count <= 3 { return "+1 (\(rest)" }
            if rest.count <= 6 { return "+1 (\(rest.prefix(3))) \(rest.dropFirst(3))" }
            if rest.count <= 10 {
                let area = rest.prefix(3)
                let mid = rest.dropFirst(3).prefix(3)
                let tail = rest.dropFirst(6)
                return "+1 (\(area)) \(mid)-\(tail)"
            }
            return raw
        }
        if raw.hasPrefix("+") {
            return raw
        }
        return formatChineseNationalDigits(raw)
    }

    private static func formatChineseNationalDigits(_ digits: String) -> String {
        // 11-digit Mainland mobile: 1XX XXXX XXXX
        if digits.hasPrefix("1") && digits.count > 3 && digits.count <= 11 {
            if digits.count <= 7 {
                return "\(digits.prefix(3)) \(digits.dropFirst(3))"
            }
            return "\(digits.prefix(3)) \(digits.dropFirst(3).prefix(4)) \(digits.dropFirst(7))"
        }
        // 400 / 800 hotlines: 400-XXX-XXXX
        if (digits.hasPrefix("400") || digits.hasPrefix("800")) && digits.count > 3 && digits.count <= 10 {
            if digits.count <= 6 {
                return "\(digits.prefix(3))-\(digits.dropFirst(3))"
            }
            return "\(digits.prefix(3))-\(digits.dropFirst(3).prefix(3))-\(digits.dropFirst(6))"
        }
        return digits
    }
}

// MARK: - Native Button Styles & Signal Indicator

private struct NativeKeypadCircleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(configuration.isPressed
                          ? Color(uiColor: .systemFill)
                          : Color(uiColor: .secondarySystemFill))
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.04)
                    : .easeOut(duration: 0.22),
                value: configuration.isPressed
            )
    }
}

private struct NativeGreenCallCircleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(Color(red: 0.20, green: 0.78, blue: 0.35))
                    .overlay(
                        Circle()
                            .fill(Color.black.opacity(configuration.isPressed ? 0.18 : 0.0))
                    )
                    .shadow(color: Color.green.opacity(0.26), radius: 8, y: 3)
            )
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.05)
                    : .spring(duration: 0.25),
                value: configuration.isPressed
            )
    }
}

private struct NativeSubtleActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(configuration.isPressed ? Color(uiColor: .tertiarySystemFill) : Color.clear)
            )
            .scaleEffect(configuration.isPressed ? 0.90 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SIMSignalIndicator: View {
    let signal: SimCardStatusWire.Signal

    var body: some View {
        switch signal {
        case .bars(let level):
            Image(systemName: "cellularbars", variableValue: Double(level) / 4)
                .accessibilityLabel("信号 \(level) 格")
        case .unknown:
            Image(systemName: "minus").accessibilityLabel("信号未知")
        case .noService:
            Image(systemName: "antenna.radiowaves.left.and.right.slash").accessibilityLabel("无服务")
        }
    }
}

// MARK: - Recent Calls & Contact Picker Sheets

private struct CallHistorySheetView: View {
    @State private var qualityCall: CallLogEntryWire?
    let state: BridgeAppState
    let onSelect: (String, Int32?) -> Void
    let onOpenSms: (String, Int32?) -> Void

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

                            if !item.isIntercepted {
                                Button { qualityCall = item } label: {
                                    Image(systemName: "chart.xyaxis.line")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.blue)
                                        .frame(width: 34, height: 44)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("通话质量")
                            }

                            if let num = item.remote_number, SMSRouting.recipient(num) != nil {
                                Button {
                                    onOpenSms(num, item.sub_id)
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
            .sheet(item: $qualityCall) { item in
                CallQualityView(state: state, callID: item.call_id, live: false)
            }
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
