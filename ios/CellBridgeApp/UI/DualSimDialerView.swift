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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var numberSize: CGFloat = 40
    @State private var dialedNumber: String = ""
    @State private var showHistorySheet = false
    @State private var pendingContactAction: ContactGatewayAction?
    @State private var showContactPicker = false
    @State private var qualityCall: CallLogEntryWire?
    @State private var historyQualityCall: CallLogEntryWire?
    @State private var suppressedZeroTap = false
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

    // In a compact landscape split, the system can hide the secondary pane.
    // Always keep the keypad visible there, with recents available as a sheet.
    private var showsInlineHistory: Bool {
        horizontalSizeClass == .regular && verticalSizeClass != .compact
    }

    public var body: some View {
        NavigationStack {
            dialerLayout
                .navigationTitle("拨号键盘")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            showContactPicker = true
                        } label: {
                            Label("通讯录选号", systemImage: "person.crop.circle.badge.plus")
                        }
                    }
                    if !showsInlineHistory {
                        ToolbarItem(placement: .topBarTrailing) {
                            historyButton
                        }
                    }
                }
        }
        .onAppear { DialerFeedbackEngine.shared.prepareAll() }
        .sheet(isPresented: $showContactPicker) {
            SystemContactPhonePicker { pickedNumber in
                let cleaned = pickedNumber.filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
                if !cleaned.isEmpty {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    dialedNumber = cleaned
                }
            }
        }
        .sheet(item: $qualityCall) { item in
            CallQualityView(state: state, callID: item.call_id, live: false)
        }
        .sheet(isPresented: $showHistorySheet, onDismiss: {
            guard let action = pendingContactAction else { return }
            pendingContactAction = nil
            state.performContactAction(action)
        }) {
            NavigationStack {
                historyList(quality: $historyQualityCall)
                    .navigationTitle("最近通话")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showHistorySheet = false }
                        }
                    }
            }
            .sheet(item: $historyQualityCall) { item in
                CallQualityView(state: state, callID: item.call_id, live: false)
            }
        }
    }

    private var historyButton: some View {
        let missedCalls = unreadMissedCallCount
        return Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            showHistorySheet = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "clock.arrow.circlepath")
                if missedCalls > 0 {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .offset(x: 3, y: -2)
                }
            }
        }
        .accessibilityLabel("最近通话")
        .accessibilityValue(missedCalls > 0 ? "\(missedCalls) 个未接来电" : "")
    }

    @ViewBuilder private var dialerLayout: some View {
        if showsInlineHistory {
            #if compiler(>=6.4) && !AIRCALL_SDK_27_0
            if #available(iOS 27.1, *) {
                ArrangementView {
                    inlineHistory
                        .splitArrangementLayoutRatio(idealVertical: 0.42)
                } secondary: {
                    dialPad
                }
                .arrangementViewStyle(.split)
            } else {
                sideBySideLayout
            }
            #else
            sideBySideLayout
            #endif
        } else {
            dialPad
        }
    }

    private var sideBySideLayout: some View {
        HStack(spacing: 0) {
            inlineHistory
            Divider()
            dialPad
        }
    }

    private var inlineHistory: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("最近通话")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal)
                .padding(.vertical, 8)
            historyList(quality: $qualityCall)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func historyList(quality: Binding<CallLogEntryWire?>) -> some View {
        CallHistoryList(
            state: state,
            qualityCall: quality,
            onSelect: { selectedNumber, subID in
                DialerFeedbackEngine.shared.playSelectionTick()
                dialedNumber = selectedNumber
                if let subID { state.selectDialLine(subID) }
                showHistorySheet = false
            },
            onOpenSms: { selectedNumber, subID in
                showHistorySheet = false
                state.openSMS(to: selectedNumber, subID: subID)
            },
            onContactAction: { action in
                if showHistorySheet {
                    pendingContactAction = action
                    showHistorySheet = false
                } else {
                    state.performContactAction(action)
                }
            }
        )
        .onAppear { markCallHistoryViewedNow() }
    }

    // A short pane (including below a horizontal fold) keeps the number
    // and line controls beside the keys, using the pane's own safe bounds.
    private var dialPad: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let grid = KeypadMetrics(size: size, accessibility: typeSize.isAccessibilitySize, simCount: state.sims.count)
            let wide = grid.wide
            let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 0))

            ScrollView {
                layout {
                    VStack(spacing: 0) {
                        compactSimAndGatewayBar(stacked: grid.stackSIMs)
                        Spacer(minLength: 8)
                        numberDisplayHeader
                            .padding(.horizontal, 12)
                        if grid.actionsByNumber { keypadActions(grid) }
                        if !wide { Spacer(minLength: 8) }
                    }
                    .frame(width: wide ? grid.headerWidth : nil)
                    .fixedSize(horizontal: false, vertical: wide)
                    keypad(grid)
                        .frame(maxWidth: .infinity)
                    if !wide { Spacer(minLength: 4) }
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onDisappear { suppressedZeroTap = false }
            .transaction { transaction in
                if reduceMotion {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
        }
    }

    private func keypad(_ grid: KeypadMetrics) -> some View {
        VStack(spacing: grid.rowSpacing) {
            ForEach(keypadRows.indices, id: \.self) { row in
                HStack(spacing: grid.columnSpacing) {
                    ForEach(keypadRows[row], id: \.digit) { item in
                        keypadButton(item: item, size: grid.keySize)
                    }
                }
            }
            if !grid.actionsByNumber { keypadActions(grid) }
        }
    }

    private func keypadActions(_ grid: KeypadMetrics) -> some View {
        HStack(spacing: grid.columnSpacing) {
            leadingUtilityButton(size: grid.keySize)
            nativeCallButton(size: grid.keySize)
            trailingBackspaceButton(size: grid.keySize)
        }
    }

    // MARK: - SIM selection and gateway status

    private func compactSimAndGatewayBar(stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.serverConnected && state.androidOnline ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(state.serverConnected && state.androidOnline
                     ? "\(state.gatewayModel) 在线"
                     : (state.serverConnected ? "等待网关上线" : "正在连接服务器…"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                if state.serverConnected, let rtt = state.signalingRttMs {
                    Text("· \(rtt)ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            layout {
                if state.sims.isEmpty {
                    ForEach(1...2, id: \.self) { slot in
                        compactSimPill(
                            slotNumber: slot,
                            carrierTitle: "待同步",
                            signal: .unknown,
                            selected: state.simPreferences.dialChoice?.slot == slot
                        ) {}
                        .disabled(true)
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
                            DialerFeedbackEngine.shared.playSelectionTick()
                            withAnimation(.snappy(duration: 0.2)) {
                                state.selectDialLine(sim.sub_id)
                            }
                        }
                        .disabled(sim.sub_id < 0)
                    }
                }
            }
            .padding(4)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 26))
            if !state.sims.isEmpty, !state.sims.contains(where: { $0.sub_id == state.selectedDialSubID }) {
                Text("原 SIM 卡不可用，请重新选卡")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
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
                    .frame(minWidth: 18)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                selected ? Color.accentColor : Color.clear,
                in: Capsule()
            )
            .foregroundStyle(selected ? Color.white : Color.primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Native Number Display & Contact Live Match

    private var numberDisplayHeader: some View {
        VStack(spacing: 2) {
            Text(dialedNumber.isEmpty ? " " : Self.formatDialedDisplay(dialedNumber))
                .font(.system(size: min(numberSize, 54)))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.head)
                .minimumScaleFactor(0.4)
                .contentTransition(.numericText())
                .accessibilityLabel(dialedNumber.isEmpty ? "输入号码" : dialedNumber)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 48)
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

            // Reserve the suggestion row so typing never moves the keys.
            HStack(spacing: 8) {
                if !dialedNumber.isEmpty, let exactName = state.displayName(for: dialedNumber) {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.caption)
                        Text(exactName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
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
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.1), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !dialedNumber.isEmpty, let region = PhoneRegion.label(for: dialedNumber) {
                    Text(region)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(-1)
                        .accessibilityLabel("号码归属地 \(region)")
                }
            }
            .frame(minHeight: 44)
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
        let digitSize = min(37, size * 0.47)
        return Button {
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
                        .font(.system(size: digitSize + 1))
                        .offset(y: 2)
                } else if item.digit == "#" {
                    Text("#")
                        .font(.system(size: digitSize * 0.85))
                } else {
                    Text(item.digit)
                        .font(.system(size: digitSize))
                    // Keep uniform vertical baseline across row 1 ("1" has no letters while "2"/"3" do)
                    Text(item.sub.isEmpty ? " " : item.sub)
                        .font(.system(size: min(10.5, size * 0.185), weight: .bold))
                        .tracking(size < 60 ? 0.8 : 2)
                        .foregroundStyle(.primary.opacity(0.68))
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(NativeKeypadCircleStyle())
        .accessibilityLabel(item.digit)
        .accessibilityIdentifier("dialer.key.\(item.digit)")
        .accessibilityHint(item.digit == "0" ? "按住输入加号" : "")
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
                .font(.system(size: min(32, size * 0.45), weight: .medium))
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
                    DialerFeedbackEngine.shared.playBackspaceTick()
                    _ = dialedNumber.popLast()
                } label: {
                    Image(systemName: "delete.left.fill")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.75))
                        .frame(width: size, height: size)
                        .contentShape(Circle())
                }
                .buttonStyle(NativeSubtleActionStyle())
                .accessibilityLabel("删除上一位")
                .accessibilityHint("按住连续删除")
                .buttonRepeatBehavior(.enabled)
                .transition(.scale.combined(with: .opacity))
            } else {
                Color.clear
                    .frame(width: size, height: size)
            }
        }
        .animation(.easeInOut(duration: 0.14), value: dialedNumber.isEmpty)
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
    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            configuration.label
                .glassEffect(.regular.tint(.green).interactive(), in: Circle())
        } else {
            classicButton(configuration)
        }
        #else
        classicButton(configuration)
        #endif
    }

    private func classicButton(_ configuration: Configuration) -> some View {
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

private struct CallHistoryList: View {
    let state: BridgeAppState
    @Binding var qualityCall: CallLogEntryWire?
    let onSelect: (String, Int32?) -> Void
    let onOpenSms: (String, Int32?) -> Void
    let onContactAction: (ContactGatewayAction) -> Void
    @State private var contactRequest: ContactRequest?

    var body: some View {
        List(state.recentCalls) { item in
            HStack(spacing: 4) {
                Button {
                    guard let number = item.callableNumber else { return }
                    onSelect(number, item.sub_id)
                } label: {
                    CallRecordLabel(state: state, item: item, isRecent: true)
                }
                .buttonStyle(.plain)
                .disabled(item.callableNumber == nil)
                .accessibilityHint("在拨号键盘中填入号码")

                if item.callableNumber != nil || !item.isIntercepted {
                    let icon = Image(systemName: "info.circle")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    Group {
                        if let number = item.callableNumber, let name = state.displayName(for: number) {
                            Button { contactRequest = .view(number) } label: { icon }
                                .accessibilityLabel("查看联系人，\(name)")
                                .accessibilityHint("轻点可编辑联系人，长按记录可查看更多操作")
                        } else {
                            Menu { actions(for: item) } label: { icon }
                                .accessibilityLabel("更多通话操作")
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("recents.info.\(item.id)")
                }
            }
            .contextMenu { actions(for: item) }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if let number = item.callableNumber {
                    Button { onOpenSms(number, item.sub_id) } label: {
                        Label("发送短信", systemImage: "message.fill")
                    }
                    .tint(.green)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if let number = item.callableNumber {
                    Button(role: .destructive) { state.addToBlacklist(number) } label: {
                        Label("拉黑", systemImage: "hand.raised.slash.fill")
                    }
                    Button { state.addToWhitelist(number) } label: {
                        Label("加入白名单", systemImage: "checkmark.shield.fill")
                    }
                    .tint(.green)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if state.recentCalls.isEmpty {
                ContentUnavailableView("暂无通话记录", systemImage: "phone.badge.clock")
            }
        }
        .modifier(ContactActionPresenter(state: state, request: $contactRequest, perform: onContactAction))
    }

    @ViewBuilder private func actions(for item: CallLogEntryWire) -> some View {
        if let number = item.callableNumber {
            ContactMenuActions(number: number, known: state.displayName(for: number) != nil,
                               request: $contactRequest)
            Button("发送短信", systemImage: "message") { onOpenSms(number, item.sub_id) }
        }
        if !item.isIntercepted {
            Button("通话质量", systemImage: "chart.xyaxis.line") { qualityCall = item }
        }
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
