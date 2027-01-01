import SwiftUI

public struct CallShieldView: View {
    @Bindable var state: BridgeAppState

    private enum ShieldPane: String, CaseIterable, Identifiable {
        case history = "拦截记录"
        case simRules = "双卡策略"
        case lists = "黑白名单"
        case cloudIntel = "云端情报"
        var id: String { rawValue }
    }

    @State private var selectedPane: ShieldPane = .history
    @State private var historySlotFilter: Int32 = -1 // -1 = all, 0 = SIM1, 1 = SIM2
    @State private var selectedRuleSlot: Int32 = 0

    @State private var newWhitelistNumber: String = ""
    @State private var newBlacklistNumber: String = ""
    @State private var newBlockedPrefix: String = ""
    @State private var newRemoteFeedURL: String = ""
    @State private var customWebhookDraft: String = ""
    @State private var showWhitelistContactPicker = false

    public init(state: BridgeAppState) {
        self.state = state
    }

    private var masterEnabled: Bool {
        state.callShieldPolicy.enabled == true
    }

    private var filteredInterceptedCalls: [CallLogEntryWire] {
        state.interceptedCalls.filter { item in
            historySlotFilter < 0 || (item.slot_index ?? 0) == historySlotFilter
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                heroControlCard
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 10)

                Picker("防护视图", selection: $selectedPane) {
                    ForEach(ShieldPane.allCases) { pane in
                        Text(pane.rawValue).tag(pane)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                switch selectedPane {
                case .history:
                    interceptHistoryList
                case .simRules:
                    simRuleConfigurationList
                case .lists:
                    listsAndPrefixesForm
                case .cloudIntel:
                    cloudIntelligenceForm
                }
            }
            .navigationTitle("骚扰拦截")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showWhitelistContactPicker) {
                SystemContactPhonePicker { pickedNumber in
                    state.addToWhitelist(pickedNumber)
                }
            }
            .onAppear {
                state.unreadInterceptCount = 0
                customWebhookDraft = state.callShieldPolicy.custom_lookup_webhook_url ?? ""
            }
        }
    }

    // MARK: - Top One-Tap Hero Control Card

    private var heroControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: masterEnabled ? "checkmark.shield.fill" : "shield.slash.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(masterEnabled ? Color.green : Color.secondary)

                VStack(alignment: .leading, spacing: 3) {
                    Text(masterEnabled ? "系统级跨平台防骚扰已开启" : "骚扰拦截当前未启用")
                        .font(.headline)
                    let intelCount = state.callShieldPolicy.cloud_intel_total_count ?? 0
                    Text("今日拦截 \(state.todayInterceptedCount) 通 · 累计 \(state.interceptedCalls.count) 通" + (intelCount > 0 ? " · 云库 \(intelCount) 条" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    state.setOneTapSmartShield(enabled: !masterEnabled)
                } label: {
                    Text(masterEnabled ? "已开启" : "一键启动")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(masterEnabled ? Color.green : Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                ForEach([Int32(0), Int32(1)], id: \.self) { slot in
                    let carrier = carrierName(forSlot: slot)
                    let rule = state.callShieldPolicy.rule(forSlot: slot)
                    let statusText = simRuleBadgeSummary(rule: rule)
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        selectedRuleSlot = slot
                        selectedPane = .simRules
                    } label: {
                        HStack(spacing: 6) {
                            simSlotBadge(slot: slot, inverted: false)

                            Text(carrier)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.76)

                            Spacer(minLength: 2)

                            HStack(spacing: 4) {
                                Circle()
                                    .fill(simBadgeColor(rule: rule))
                                    .frame(width: 6, height: 6)
                                Text(statusText)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Pane 1: Intercepted Call History

    private var interceptHistoryList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                allSlotsFilterChip
                simSlotFilterChip(slot: 0)
                simSlotFilterChip(slot: 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            List {
                if filteredInterceptedCalls.isEmpty {
                    ContentUnavailableView(
                        "暂无骚扰拦截记录",
                        systemImage: "shield.lefthalf.filled.badge.checkmark",
                        description: Text("所有在安卓网关侧静默拒接的营销、虚拟号段、黑名单及漫游保号来电都会在此实时留存，不会打扰 iPhone 响铃。")
                    )
                } else {
                    ForEach(filteredInterceptedCalls) { item in
                        interceptHistoryRow(item)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private var allSlotsFilterChip: some View {
        let selected = historySlotFilter == -1
        return Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            withAnimation(.snappy(duration: 0.2)) {
                historySlotFilter = -1
            }
        } label: {
            Text("全部 (\(state.interceptedCalls.count))")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(selected ? Color.accentColor : Color(.secondarySystemBackground), in: Capsule())
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func simSlotFilterChip(slot: Int32) -> some View {
        let selected = historySlotFilter == slot
        let count = state.interceptedCalls.filter { ($0.slot_index ?? 0) == slot }.count
        let carrier = carrierName(forSlot: slot)

        return Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            withAnimation(.snappy(duration: 0.2)) {
                historySlotFilter = slot
            }
        } label: {
            HStack(spacing: 5) {
                simSlotBadge(slot: slot, inverted: selected)

                Text(carrier)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text("(\(count))")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .opacity(0.82)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(selected ? Color.accentColor : Color(.secondarySystemBackground), in: Capsule())
            .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func interceptHistoryRow(_ item: CallLogEntryWire) -> some View {
        let rawNum = item.remote_number ?? "未知号码"
        let contactName = state.displayName(for: rawNum)
        let ts = item.started_at_ms?.value ?? 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(contactName.map { "\($0) (\(rawNum))" } ?? rawNum)
                    .font(.body.weight(.semibold))
                Spacer()
                Text(item.interceptBadgeLabel)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.14), in: Capsule())
            }

            HStack(spacing: 5) {
                let slot = resolvedSlot(forItem: item)
                simSlotBadge(slot: slot, inverted: false)

                Text("\(carrierName(forItem: item, slot: slot)) · \(item.intercept_detail ?? "已静默拦截")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                if ts > 0 {
                    Text(BridgeTimestampFormatter.formatListTimestamp(ms: ts))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !rawNum.isEmpty && rawNum != "未知号码" && rawNum.contains(where: \.isNumber) {
                HStack(spacing: 12) {
                    Button {
                        state.addToWhitelist(rawNum)
                    } label: {
                        Label("加白放行", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        state.placeCall(to: rawNum, subID: item.sub_id)
                    } label: {
                        Label("回拨", systemImage: "phone.arrow.up.right")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.blue)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        state.selectedTab = .sms
                        state.pendingNavigationSmsPeer = PhoneNumberNormalizer.normalize(rawNum)
                    } label: {
                        Label("发短信", systemImage: "message")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Pane 2: Per-SIM Granular Policies

    private var simRuleConfigurationList: some View {
        let curRule = state.callShieldPolicy.rule(forSlot: selectedRuleSlot)

        return Form {
            Section {
                HStack(spacing: 6) {
                    ForEach([Int32(0), Int32(1)], id: \.self) { slot in
                        let selected = selectedRuleSlot == slot
                        Button {
                            guard selectedRuleSlot != slot else { return }
                            DialerFeedbackEngine.shared.playSelectionTick()
                            withAnimation(.snappy(duration: 0.2)) {
                                selectedRuleSlot = slot
                            }
                        } label: {
                            HStack(spacing: 6) {
                                simSlotBadge(slot: slot, inverted: selected)

                                Text(carrierName(forSlot: slot))
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.76)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(selected ? Color.accentColor : Color.clear, in: Capsule())
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(Color(.tertiarySystemFill), in: Capsule())
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
            } header: {
                Text("双卡独立防护策略 (跨 ROM 独立引擎 + 系统规则实时同步)")
            } footer: {
                Text("在 Pixel / 类原生 / 三星 / 小米等任意 Android 13+ 系统上由 AirCall 独立完成系统级拦截；在 ColorOS / OxygenOS 等系统上同时与系统「骚扰拦截」规则、黑白名单及云端号码库保持双向实时同步。")
            }

            Section {
                Toggle("开启本卡来电拦截防护", isOn: ruleBinding(\.enabled, default: true))

                Toggle(isOn: ruleBinding(\.block_all_incoming, default: false)) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("一键拦截本卡全部来电 (漫游/保号卡模式)")
                            .fontWeight(.medium)
                        Text("适合境外漫游卡或纯收验证码副卡：所有呼入电话静默拒接并写入拦截记录，白名单与短信不受影响。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.orange)
            } header: {
                HStack(spacing: 5) {
                    simSlotBadge(slot: selectedRuleSlot, inverted: false)
                    Text("\(carrierName(forSlot: selectedRuleSlot)) · 主控与保号防漫游")
                }
            }

            Section {
                Toggle(isOn: ruleBinding(\.block_marketing, default: true)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截营销与 AI 推销专线 (400 / 800 / 1010 / 95)")
                        Text("自动精准识别 7–8 位 95 营销号，放行 955xx 银行及 100xx 运营商官方短号")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: ruleBinding(\.block_virtual_operators, default: true)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截虚拟运营商高频骚扰号段")
                        Text("自动拦截 170 / 171 / 162 / 165 / 167 开头陌生来电")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: ruleBinding(\.block_international, default: false)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截境外与国际长途来电")
                        Text("拦截非 +86 / 0086 的国际冠字诈骗呼入 (境外漫游卡请勿勾选)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("拦截隐藏 / 未知主叫号码", isOn: ruleBinding(\.block_anonymous, default: true))

                Toggle(isOn: ruleBinding(\.block_strangers, default: false)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截所有陌生号码 (仅限通讯录与白名单)")
                        Text("采用零知识 SHA-256 哈希同步本机 iPhone 通讯录白名单，不向安卓端明文上传通讯录")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("智能号码识别规则")
            }
            .disabled(curRule.enabled == false || curRule.block_all_incoming == true)

            Section {
                Toggle(isOn: ruleBinding(\.allow_repeated_calls, default: true)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("3 分钟内连续重拨自动放行")
                        Text("防止误拦快递、外卖或紧急联系人 (不影响黑名单与漫游全拦模式)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("开启夜间定时静音拦截", isOn: ruleBinding(\.quiet_hours_enabled, default: false))

                if curRule.quiet_hours_enabled == true {
                    Picker("开始时间", selection: quietHourBinding(\.quiet_start_minute, defaultHour: 23)) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }
                    Picker("结束时间", selection: quietHourBinding(\.quiet_end_minute, defaultHour: 8)) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }
                }
            } header: {
                Text("防误拦与定时免打扰")
            }
            .disabled(curRule.enabled == false || curRule.block_all_incoming == true)
        }
    }

    // MARK: - Pane 3: Whitelist, Blacklist & Custom Prefixes

    private var listsAndPrefixesForm: some View {
        Form {
            Section {
                HStack {
                    TextField("输入放行号码 (如 95555 或亲友手机)", text: $newWhitelistNumber)
                        .keyboardType(.phonePad)
                    Button {
                        showWhitelistContactPicker = true
                    } label: {
                        Image(systemName: "person.crop.circle.badge.plus")
                    }
                    .buttonStyle(.borderless)
                    Button("添加") {
                        state.addToWhitelist(newWhitelistNumber)
                        newWhitelistNumber = ""
                    }
                    .disabled(newWhitelistNumber.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                let whitelist = state.callShieldPolicy.whitelist_numbers ?? []
                if whitelist.isEmpty {
                    Text("暂无手动白名单号码")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(whitelist, id: \.self) { num in
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(state.displayName(for: num).map { "\($0) (\(num))" } ?? num)
                            Spacer()
                            Button(role: .destructive) {
                                state.removeFromWhitelist(num)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("白名单号码 (最高优先级 · 永不拦截)")
            }

            Section {
                HStack {
                    TextField("输入拉黑号码", text: $newBlacklistNumber)
                        .keyboardType(.phonePad)
                    Button("拉黑") {
                        state.addToBlacklist(newBlacklistNumber)
                        newBlacklistNumber = ""
                    }
                    .disabled(newBlacklistNumber.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                let blacklist = state.callShieldPolicy.blacklist_numbers ?? []
                if blacklist.isEmpty {
                    Text("暂无黑名单号码 (也可在最近通话中左滑一键拉黑)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(blacklist, id: \.self) { num in
                        HStack {
                            Image(systemName: "hand.raised.slash.fill")
                                .foregroundStyle(.red)
                            Text(num)
                            Spacer()
                            Button(role: .destructive) {
                                state.removeFromBlacklist(num)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("黑名单号码 (一律静默拒接)")
            }

            Section {
                HStack {
                    TextField("自定义号段前缀 (如 952、0216、+852)", text: $newBlockedPrefix)
                        .keyboardType(.phonePad)
                    Button("添加") {
                        state.addBlockedPrefix(newBlockedPrefix)
                        newBlockedPrefix = ""
                    }
                    .disabled(newBlockedPrefix.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                let prefixes = state.callShieldPolicy.blocked_prefixes ?? []
                if prefixes.isEmpty {
                    Text("支持按开头数字批量拦截固定区号或营销号段")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(prefixes, id: \.self) { pref in
                        HStack {
                            Image(systemName: "number.square.fill")
                                .foregroundStyle(.orange)
                            Text("\(pref)* 开头来电")
                            Spacer()
                            Button(role: .destructive) {
                                state.removeBlockedPrefix(pref)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("自定义号段前缀批量拦截")
            }
        }
    }

    // MARK: - Pane 4: Self-Hosted Cloud Spam Intelligence Center (Plan C)

    private var cloudIntelligenceForm: some View {
        let totalCount = state.callShieldPolicy.cloud_intel_total_count ?? 0
        let fedCount = state.callShieldPolicy.cloud_intel_federated_count ?? 0
        let lastSyncMs = state.callShieldPolicy.last_feed_sync_at_ms?.value ?? 0
        let lastStatus = state.callShieldPolicy.last_feed_sync_status ?? ""

        return Form {
            Section {
                HStack {
                    Label("自建云端情报库总量", systemImage: "externaldrive.badge.shield.checkmark")
                    Spacer()
                    Text("\(totalCount) 条规则")
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                }

                HStack {
                    Label("多机联邦沉淀 (如一加云标记)", systemImage: "antenna.radiowaves.left.and.right")
                    Spacer()
                    Text("\(fedCount) 条")
                        .foregroundStyle(.secondary)
                }

                if !lastStatus.isEmpty || lastSyncMs > 0 {
                    VStack(alignment: .leading, spacing: 3) {
                        if !lastStatus.isEmpty {
                            Text(lastStatus)
                                .font(.caption)
                        }
                        if lastSyncMs > 0 {
                            Text("上次同步：\(BridgeTimestampFormatter.formatListTimestamp(ms: lastSyncMs))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    state.triggerRemoteShieldFeedRefresh()
                } label: {
                    Label("立即拉取并更新远程订阅库", systemImage: "arrow.clockwise.icloud")
                }
            } header: {
                Text("自建云端骚扰情报中心")
            } footer: {
                Text("所有规则与沉淀号码均存储在你自建的 cellbridge-server SQLite 中，供名下 Pixel / 类原生 / 三星 / 小米等所有 Android 13+ 网关共享。")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { state.callShieldPolicy.cloud_lookup_enabled ?? true },
                    set: { val in
                        state.updateCallShieldPolicy { pol in
                            pol.cloud_lookup_enabled = val
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("陌生来电毫秒级云端查验 (<240ms)")
                        Text("手机无需下载庞大离线库：陌生来电在系统振铃前由服务端索引实时核验，断网或超时自动无感放行")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { state.callShieldPolicy.federated_learning_enabled ?? true },
                    set: { val in
                        state.updateCallShieldPolicy { pol in
                            pol.federated_learning_enabled = val
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("多设备联邦情报自动反向沉淀")
                        Text("一加 / ColorOS 网关捕获的系统云端标记骚扰号与 RUS 云控诈骗号自动沉淀入库 (90 天自动老化)，反向保护其它安卓手机")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("跨系统云端联防引擎")
            }

            Section {
                Picker("自动更新周期", selection: Binding(
                    get: { Int(state.callShieldPolicy.feed_refresh_interval_hours ?? 12) },
                    set: { hours in
                        state.updateCallShieldPolicy { pol in
                            pol.feed_refresh_interval_hours = Int32(hours)
                        }
                    }
                )) {
                    Text("每 6 小时").tag(6)
                    Text("每 12 小时").tag(12)
                    Text("每 24 小时").tag(24)
                    Text("每 72 小时").tag(72)
                }

                HStack {
                    TextField("订阅 URL (支持 TXT / CSV / JSON 号码与号段*)", text: $newRemoteFeedURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("订阅") {
                        state.addRemoteShieldFeedURL(newRemoteFeedURL)
                        newRemoteFeedURL = ""
                    }
                    .disabled(newRemoteFeedURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                let feeds = state.callShieldPolicy.remote_feed_urls ?? []
                if feeds.isEmpty {
                    Text("尚未配置远程订阅源 (支持纯文本号码/9528*号段列表或 JSON 规则集)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(feeds, id: \.self) { url in
                        HStack {
                            Image(systemName: "link.icloud")
                                .foregroundStyle(.blue)
                            Text(url)
                                .font(.caption)
                                .lineLimit(2)
                            Spacer()
                            Button(role: .destructive) {
                                state.removeRemoteShieldFeedURL(url)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("服务端定时规则订阅源")
            }

            Section {
                TextField("https://example.com/check?number={number}", text: $customWebhookDraft)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack {
                    Button("保存查号接口") {
                        let cleaned = customWebhookDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        state.updateCallShieldPolicy { pol in
                            pol.custom_lookup_webhook_url = cleaned
                        }
                        state.pairingBannerMessage = cleaned.isEmpty ? "已清除自定义实时查号接口" : "已保存自定义实时查号 Webhook"
                    }
                    if !(state.callShieldPolicy.custom_lookup_webhook_url ?? "").isEmpty {
                        Spacer()
                        Button("清除", role: .destructive) {
                            customWebhookDraft = ""
                            state.updateCallShieldPolicy { pol in
                                pol.custom_lookup_webhook_url = ""
                            }
                        }
                    }
                }
            } header: {
                Text("可选第三方实时查号 Webhook")
            } footer: {
                Text("支持 GET {number} 占位符或 POST JSON，返回 {\"blocked\":true,\"label\":\"诈骗\"} 即自动拦截并在服务端缓存 30 天。")
            }
        }
    }

    // MARK: - Helpers & Bindings

    private func simSlotBadge(slot: Int32, inverted: Bool) -> some View {
        Text("\(slot + 1)")
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .frame(width: 16, height: 15)
            .background(
                inverted ? Color.white : Color.primary.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
            )
            .foregroundStyle(inverted ? Color.accentColor : Color.primary.opacity(0.8))
    }

    private func carrierName(forSlot slot: Int32) -> String {
        if let matched = state.sims.first(where: { ($0.slot_index ?? 0) == slot }),
           let name = matched.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return "待同步"
    }

    private func resolvedSlot(forItem item: CallLogEntryWire) -> Int32 {
        if let slot = item.slot_index, slot == 0 || slot == 1 {
            return slot
        }
        if let sub = item.sub_id,
           let matched = state.sims.first(where: { $0.sub_id == sub }),
           let slot = matched.slot_index {
            return slot
        }
        if (item.sim_label ?? "").contains("2") {
            return 1
        }
        return 0
    }

    private func carrierName(forItem item: CallLogEntryWire, slot: Int32) -> String {
        if let matched = state.sims.first(where: { ($0.slot_index ?? 0) == slot }),
           let name = matched.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        let stripped = (item.sim_label ?? "")
            .replacingOccurrences(of: "SIM1", with: "")
            .replacingOccurrences(of: "SIM2", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? "卡\(slot + 1)" : stripped
    }

    private func simRuleBadgeSummary(rule: SimShieldRuleWire) -> String {
        guard masterEnabled, rule.enabled != false else { return "未开启" }
        if rule.block_all_incoming == true { return "保号全拦" }
        if rule.block_strangers == true { return "仅通讯录" }
        return "智能防护"
    }

    private func simBadgeColor(rule: SimShieldRuleWire) -> Color {
        guard masterEnabled, rule.enabled != false else { return .gray }
        if rule.block_all_incoming == true { return .orange }
        return .green
    }

    private func ruleBinding(_ keyPath: WritableKeyPath<SimShieldRuleWire, Bool?>, default defaultValue: Bool) -> Binding<Bool> {
        let slot = selectedRuleSlot
        let matchedSub = state.sims.first(where: { ($0.slot_index ?? 0) == slot })?.sub_id ?? 0
        return Binding(
            get: {
                state.callShieldPolicy.rule(forSlot: slot)[keyPath: keyPath] ?? defaultValue
            },
            set: { newValue in
                state.updateCallShieldPolicy { pol in
                    if newValue {
                        pol.enabled = true
                    }
                    pol.updateRule(forSlot: slot) { r in
                        if matchedSub > 0 { r.sub_id = matchedSub }
                        r[keyPath: keyPath] = newValue
                    }
                }
            }
        )
    }

    private func quietHourBinding(_ keyPath: WritableKeyPath<SimShieldRuleWire, Int32?>, defaultHour: Int) -> Binding<Int> {
        let slot = selectedRuleSlot
        return Binding(
            get: {
                let mins = Int(state.callShieldPolicy.rule(forSlot: slot)[keyPath: keyPath] ?? Int32(defaultHour * 60))
                return (mins / 60).clamped(to: 0...23)
            },
            set: { newHour in
                state.updateCallShieldPolicy { pol in
                    pol.updateRule(forSlot: slot) { r in
                        r[keyPath: keyPath] = Int32(newHour * 60)
                    }
                }
            }
        )
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}
