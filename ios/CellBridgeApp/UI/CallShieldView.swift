import SwiftUI

public struct CallShieldView: View {
    private enum Destination: Hashable {
        case line(Int32)
        case numbers
        case cloud
        case intercept(String)
    }

    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var selection: Destination?
    let state: BridgeAppState
    @State private var filter: Int32 = -1
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(state: BridgeAppState) {
        self.state = state
    }

    private var policy: CallShieldPolicyWire { state.callShieldPolicy }
    private var enabled: Bool { policy.enabled == true }
    private var lines: [ShieldLine] { [0, 1].map { ShieldLine(slot: $0, sims: state.sims) } }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selection) {
                Section {
                    masterSwitch
                    ForEach(lines) { line in
                        NavigationLink(value: Destination.line(line.id)) {
                            lineLabel(line)
                        }
                        .accessibilityIdentifier("shield.line.\(line.id + 1)")
                    }
                } footer: {
                    if !state.isDemoMode && !state.serverConnected {
                        Text("中继未连接，设置将在重连后同步。")
                    }
                }

                Section {
                    NavigationLink(value: Destination.numbers) {
                        let count = (policy.whitelist_numbers?.count ?? 0) + (policy.blacklist_numbers?.count ?? 0)
                            + (policy.blocked_prefixes?.count ?? 0)
                        LabeledContent {
                            Text("\(count) 条")
                        } label: {
                            Label("号码名单", systemImage: "person.crop.rectangle.stack")
                        }
                    }
                    .accessibilityIdentifier("shield.numbers")
                    NavigationLink(value: Destination.cloud) {
                        LabeledContent {
                            Text(policy.cloud_lookup_enabled == true ? (enabled ? "已开启" : "已暂停") : "已关闭")
                        } label: {
                            Label("云端识别", systemImage: "icloud")
                        }
                    }
                    .accessibilityIdentifier("shield.cloud")
                }

                history
            }
            .listStyle(.insetGrouped)
            .navigationTitle("骚扰拦截")
            .navigationSplitViewColumnWidth(min: 300, ideal: 370, max: 440)
            .onAppear { state.unreadInterceptCount = 0 }
        } detail: {
            switch selection {
            case .line(let slot):
                ShieldRuleView(state: state, slot: slot)
                    .id(slot)
            case .numbers:
                ShieldNumbersView(state: state)
            case .cloud:
                ShieldCloudView(state: state)
            case .intercept(let id):
                if let item = state.interceptedCalls.first(where: { $0.id == id }) {
                    InterceptDetails(state: state, item: item)
                        .id(id)
                } else {
                    ContentUnavailableView("记录已移除", systemImage: "phone.down")
                }
            case nil:
                // A useful initial detail without pushing a card on compact displays.
                ShieldRuleView(state: state, slot: lines.first(where: { line in
                    state.sims.contains { $0.slot_index == line.id }
                })?.id ?? 0)
            }
        }
        .adaptiveColumns($columns, selection: selection)
        .onChange(of: filter) {
            if case .intercept = selection { selection = nil }
        }
    }

    private var masterSwitch: some View {
        Toggle(isOn: Binding(
            get: { enabled },
            set: { value in state.setOneTapSmartShield(enabled: value) }
        )) {
            HStack(spacing: 12) {
                Image(systemName: enabled ? "checkmark.shield.fill" : "shield.slash.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background((enabled ? Color.green : .gray).gradient, in: RoundedRectangle(cornerRadius: 9))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("拦截骚扰来电").font(.headline)
                    Text("今天已拦截 \(state.todayInterceptedCount) 通")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
        }
        .accessibilityIdentifier("shield.master")
    }

    private func lineLabel(_ line: ShieldLine) -> some View {
        let rule = line.rule(in: policy)
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return HStack(spacing: 12) {
            SIMSlotBadge(slot: Int(line.id + 1)).frame(minWidth: 36)
            layout {
                Text(line.name).lineLimit(1)
                if !large { Spacer(minLength: 0) }
                Group {
                    if !enabled { Text("已暂停") }
                    else if rule.enabled != true { Text("已关闭") }
                    else if rule.block_all_incoming == true { Text("拦截全部").foregroundStyle(.orange) }
                    else if rule.block_strangers == true { Text("拦截陌生号码") }
                    else { Text("按规则拦截") }
                }
                .foregroundStyle(.secondary)
                .font(.subheadline)
                .layoutPriority(1)
            }
        }
        .padding(.vertical, 3)
    }

    private var history: some View {
        let all = state.interceptedCalls
        let calls = filter < 0 ? all : all.filter { $0.historySlot(in: state.sims) == filter }
        return Section {
            if calls.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "phone.down").font(.title2).foregroundStyle(.secondary)
                    Text(filter < 0 ? "暂无拦截记录" : "这张卡暂无拦截记录").font(.headline)
                    if filter >= 0 {
                        Button("查看全部记录") { filter = -1 }.buttonStyle(.borderless)
                    } else {
                        Text("被拦截的来电会显示在这里。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                ForEach(calls) { item in
                    NavigationLink(value: Destination.intercept(item.id)) {
                        CallRecordLabel(state: state, item: item)
                    }
                    .accessibilityIdentifier("shield.history.\(item.id)")
                    .contextMenu {
                        if let number = item.callableNumber {
                            Button("复制号码", systemImage: "doc.on.doc") { UIPasteboard.general.string = number }
                            messageButton(number, item)
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        if let number = item.callableNumber { messageButton(number, item).tint(.green) }
                    }
                }
            }
        } header: {
            HStack {
                Text("拦截记录").accessibilityAddTraits(.isHeader)
                Spacer()
                Menu {
                    Picker("按 SIM 卡筛选", selection: $filter) {
                        Text("全部（\(all.count)）").tag(Int32(-1))
                        ForEach(lines) { line in
                            let count = all.filter { $0.historySlot(in: state.sims) == line.id }.count
                            Label("\(line.name)（\(count)）", systemImage: "\(line.id + 1).square.fill").tag(line.id)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if filter >= 0 { SIMSlotBadge(slot: Int(filter + 1)) }
                        Text(filter < 0 ? "全部" : "卡\(filter + 1)")
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .foregroundStyle(Color.accentColor)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("筛选拦截记录")
                .accessibilityIdentifier("shield.filter")
            }
            .textCase(nil)
        }
    }

    private func messageButton(_ number: String, _ item: CallLogEntryWire) -> some View {
        Button("发送短信", systemImage: "message") { state.openSMS(to: number, subID: item.sub_id) }
    }
}

private struct InterceptDetails: View {
    let state: BridgeAppState
    let item: CallLogEntryWire
    @State private var confirmingCall = false

    private var canCall: Bool {
        guard state.canControlGateway, state.activeCall == nil, !state.callUIManager.hasActiveCall,
              let id = item.sub_id else { return false }
        return state.sims.contains { $0.sub_id == id }
    }

    var body: some View {
        let number = item.callableNumber
        let name = number.flatMap { state.displayName(for: $0) }
        List {
            VStack(spacing: 7) {
                ContactAvatar(name: name, size: 68)
                Text(name ?? number ?? "未知号码").font(.title2.weight(.semibold))
                if name != nil, let number { Text(number).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .textSelection(.enabled)
            Section {
                LabeledContent("拦截原因", value: item.interceptBadgeLabel)
                LabeledContent("来电卡") {
                    HStack(spacing: 6) {
                        if let slot = item.historySlot(in: state.sims) { SIMSlotBadge(slot: Int(slot) + 1) }
                        Text(item.historyCarrier(in: state.sims))
                    }
                }
                if let number, let region = PhoneRegion.label(for: number) {
                    LabeledContent("号码归属地", value: region)
                }
                if let ms = item.started_at_ms?.value, ms > 0 {
                    LabeledContent("来电时间") {
                        Text(Date(timeIntervalSince1970: Double(ms) / 1000), format: .dateTime.year().month().day().hour().minute())
                    }
                }
            } footer: {
                if let detail = item.intercept_detail, !detail.isEmpty { Text(detail) }
            }
            if let number {
                actions(number)
            }
        }
        .navigationTitle("拦截详情")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func actions(_ number: String) -> some View {
        let allowed = ShieldNumberKind.allow.contains(number, in: state.callShieldPolicy)
        let blocked = ShieldNumberKind.block.contains(number, in: state.callShieldPolicy)
        return Section {
            Button("发送短信", systemImage: "message") { state.openSMS(to: number, subID: item.sub_id) }
                .accessibilityIdentifier("shield.detail.sms")
            Button("回拨", systemImage: "phone") { confirmingCall = true }
                .disabled(!canCall)
                .confirmationDialog("回拨 \(number)？", isPresented: $confirmingCall, titleVisibility: .visible) {
                    Button("使用\(item.historyCarrier(in: state.sims))回拨") {
                        if canCall { state.placeCall(to: number, subID: item.sub_id) }
                    }
                }
            Button("复制号码", systemImage: "doc.on.doc") { UIPasteboard.general.string = number }
            Button(allowed ? "已在白名单" : blocked ? "移到白名单" : "加入白名单", systemImage: "checkmark.shield") {
                state.addToWhitelist(number)
            }
            .disabled(allowed)
            .accessibilityIdentifier("shield.detail.allow")
        } footer: {
            if blocked { Text("移到白名单后，将从黑名单中移除此号码。") }
        }
    }
}
