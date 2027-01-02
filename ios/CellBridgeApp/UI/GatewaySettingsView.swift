@preconcurrency import AVFoundation
import SwiftUI
import UIKit

private struct GatewayNodePicker: View {
    @Binding var selection: SharedKeychain.NodeSelection
    let endpoints: [String]

    private func title(_ index: Int) -> String {
        guard endpoints.indices.contains(index) else { return "节点 \(index + 1)" }
        let endpoint = endpoints[index]
        let title = SharedKeychain.nodeTitle(for: endpoint)
        if endpoints.count == 2 && title == SharedKeychain.nodeTitle(for: endpoints[1 - index]) {
            return "\(title) · \(SharedKeychain.compactHostPort(endpoint))"
        }
        return title
    }

    var body: some View {
        Picker("连接方式", selection: $selection) {
            Text("自动优选").tag(SharedKeychain.NodeSelection.automatic)
            Text(title(0)).tag(SharedKeychain.NodeSelection.primary)
            if endpoints.count == 2 {
                Text(title(1)).tag(SharedKeychain.NodeSelection.secondary)
            } else if selection == .secondary {
                Text("原选节点不可用").tag(SharedKeychain.NodeSelection.secondary).disabled(true)
            }
        }
    }
}

private struct GatewayEgressRow: View {
    let endpoints: [String]
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var exitIP: EgressIP?
    @State private var isLoading = true
    @State private var refreshID = 0

    private var isVisible: Bool { enabled && scenePhase == .active }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("本机出口 IP · ezip.net.cn")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let exitIP {
                    Text(exitIP.address)
                        .font(.subheadline.monospaced())
                        .privacySensitive()
                        .textSelection(.enabled)
                    if let country = exitIP.countryName {
                        if let region = exitIP.suggestedRegion(for: endpoints) {
                            Text("\(country) · 建议使用\(region.title)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.tint)
                        } else {
                            Text(country).font(.subheadline)
                        }
                    }
                } else {
                    Text(isLoading ? "正在查询…" : "暂时无法查询，可手动选择节点")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Button { refreshID += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("刷新出口 IP")
                .buttonStyle(.borderless)
            }
        }
        // This task only exists on the paired gateway screen, never in the connection path.
        .task(id: isVisible ? refreshID : nil) {
            exitIP = nil
            guard isVisible else { return }
            isLoading = true
            let result = try? await EgressIP.lookup()
            guard !Task.isCancelled else { return }
            exitIP = result
            isLoading = false
        }
    }
}

enum GatewayDestination: Hashable {
    case device, alerts, audio, advanced
}

// Read once on entry or after a pairing change. A layout pass should neither
// access the keychain nor re-seed an editor that already has unsaved changes.
private struct GatewayProfile: Equatable {
    let primary: String
    let secondary: String
    let jwt: String
    let aes: String
    let ca: String

    static var current: Self {
        Self(primary: SharedKeychain.serverWSSURL, secondary: SharedKeychain.secondaryServerWSSURL,
             jwt: SharedKeychain.iosSignedJWT, aes: SharedKeychain.smsAESKeyBase64, ca: SharedKeychain.serverRootCAPEM)
    }
}

public struct GatewaySettingsView: View {
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var selection: GatewayDestination?
    @Bindable var state: BridgeAppState

    @State private var showQRScanner: Bool = false
    @State private var showPairingSheet: Bool = false
    @State private var confirmClearData: Bool = false
    @State private var currentProbe: UUID?
    @State private var nodeReports: [SharedKeychain.HealthNodeProbeReport] = []
    @State private var selectedMode: CallUIModePreference = .auto
    @State private var bannerMessage: String?

    @State private var profile: GatewayProfile?
    @State private var nodeSelection: SharedKeychain.NodeSelection = .automatic

    private var wssURL: String { profile?.primary ?? "" }
    private var secondaryWSSURL: String { profile?.secondary ?? "" }

    private var configuredEndpoints: [String] {
        SharedKeychain.buildDistinctWSSEndpoints(primary: wssURL, secondary: secondaryWSSURL)
    }

    private var isProbingNodes: Bool { currentProbe != nil }

    private var isInCall: Bool { state.activeCall != nil || state.callUIManager.hasActiveCall }

    private var isPaired: Bool {
        let hasCustomHost = !wssURL.contains("127.0.0.1") && !wssURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasCustomHost && profile?.jwt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var hasGateway: Bool { isPaired || state.isDemoMode }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selection) {
                if hasGateway {
                    GatewayStatusView(state: state)
                    if !state.latestAlerts.isEmpty {
                        alertSection
                    }
                    if !state.isDemoMode {
                        nodeSection
                    }
                } else {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.title2.weight(.medium)).foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 13))
                            VStack(alignment: .leading, spacing: 5) {
                                Text("连接安卓网关").font(.headline)
                                Text("配对后可查看双卡信号、电量和通话状态。")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        pairingActions
                    }
                }

                Section {
                    if hasGateway {
                        NavigationLink(value: GatewayDestination.audio) {
                            LabeledContent {
                                Text(audioSummary).font(.subheadline)
                            } label: {
                                Label("通话音频", systemImage: "waveform")
                            }
                        }
                    }
                    Picker(selection: $selectedMode) {
                        Text("自动").tag(CallUIModePreference.auto)
                        Text("CallKit").tag(CallUIModePreference.callKit)
                        Text("LiveCommunicationKit").tag(CallUIModePreference.liveCommunicationKit)
                    } label: {
                        Label("来电界面", systemImage: "phone.fill")
                    }
                    .disabled(isInCall)
                    .onChange(of: selectedMode) { _, newMode in
                        guard !isInCall, SharedKeychain.callUIModeRaw != newMode.rawValue else { return }
                        DialerFeedbackEngine.shared.playSelectionTick()
                        SharedKeychain.callUIModeRaw = newMode.rawValue
                        state.callUIManager.updateModePreference(newMode)
                    }
                } header: {
                    Text("通话")
                } footer: {
                    if selectedMode == .auto {
                        Text("当前使用 \(state.callUIManager.activeBackendName)")
                    }
                }

                Section("管理") {
                    NavigationLink(value: GatewayDestination.advanced) {
                        Label("节点地址与证书密钥", systemImage: "server.rack")
                    }
                    if hasGateway {
                        DisclosureGroup {
                            pairingActions
                        } label: {
                            Label("配对其他网关", systemImage: "qrcode.viewfinder")
                        }
                    }
                    if isPaired || !state.allMessages.isEmpty || !state.recentCalls.isEmpty {
                        Button(role: .destructive) {
                            confirmClearData = true
                        } label: {
                            Label("解除配对并清除本地记录", systemImage: "trash")
                        }
                        .disabled(isInCall)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("网关")
            .navigationSplitViewColumnWidth(min: 320, ideal: 375, max: 450)
            .toolbar {
                if hasGateway && !state.isDemoMode {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            if state.canControlGateway {
                                state.triggerRemoteCommand(.forceSyncStatus)
                            } else {
                                state.wsClient.ensureConnectedNow()
                                bannerMessage = state.serverConnected ? "安卓网关离线" : "正在连接中继…"
                            }
                        } label: {
                            if state.gatewayCommandPending {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(state.gatewayCommandPending)
                        .accessibilityLabel("刷新网关状态")
                    }
                }
            }
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: selection) { _, destination in
            columns = destination == nil ? .all : .automatic
        }
        .onChange(of: hasGateway) { _, paired in
            if !paired && selection != .advanced { selection = nil }
        }
        .onChange(of: state.latestAlerts.isEmpty) { _, empty in
            if empty && selection == .alerts { selection = nil }
        }
        .onChange(of: state.gatewayCommandMessage) { _, message in
            if let message, state.lastGatewayCommand == .forceSyncStatus { bannerMessage = message }
        }
        .onAppear {
            syncLocalFieldsFromKeychain()
        }
        .onChange(of: state.pairingBannerMessage) { _, msg in
            guard msg != nil else { return }
            syncLocalFieldsFromKeychain()
        }
        .sheet(isPresented: $showQRScanner) {
            PairingQRScannerSheet { scannedCode in
                showQRScanner = false
                if let url = URL(string: scannedCode), scannedCode.lowercased().hasPrefix("cellbridge://") {
                    state.handlePairingDeepLink(url)
                    bannerMessage = "已识别二维码，正在完成配对…"
                } else {
                    showPairingSheet = true
                }
            }
        }
        .sheet(isPresented: $showPairingSheet) {
            ManualPairingSheet(state: state) { successMsg in
                syncLocalFieldsFromKeychain()
                bannerMessage = successMsg
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "确认解除当前网关配对，并清除本机缓存的短信与通话记录？",
            isPresented: $confirmClearData,
            titleVisibility: .visible
        ) {
            Button("解除配对并清除数据", role: .destructive) {
                guard !isInCall else { return }
                selection = nil
                state.resetAllCredentialsAndLocalHistory()
                nodeReports = []
                syncLocalFieldsFromKeychain()
            }
            Button("取消", role: .cancel) {}
        }
        .overlay(alignment: .top) {
            if let msg = bannerMessage {
                AirCallBanner(message: msg)
                    .task(id: msg) {
                        try? await Task.sleep(for: .seconds(2.3))
                        guard !Task.isCancelled, bannerMessage == msg else { return }
                        bannerMessage = nil
                    }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .advanced:
            if let profile {
                AdvancedGatewaySettingsView(state: state, profile: profile, activeNode: nodeSelection) { msg in
                    selection = nil
                    syncLocalFieldsFromKeychain()
                    bannerMessage = msg
                }
            }
        case .audio:
            GatewayAudioSettings(state: state)
        case .alerts:
            List(state.latestAlerts) { alert in
                VStack(alignment: .leading, spacing: 6) {
                    Text(alert.title ?? "系统通知").font(.headline)
                    if let body = alert.body { Text(body).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("网关告警")
            .navigationBarTitleDisplayMode(.inline)
        case .device, nil:
            if hasGateway {
                GatewayDeviceDetails(state: state)
            } else {
                ContentUnavailableView {
                    Label("尚未连接网关", systemImage: "antenna.radiowaves.left.and.right")
                } description: {
                    Text("在安卓网关上打开配对二维码，或使用服务器生成的一次性配对码。")
                } actions: {
                    pairingActions
                }
            }
        }
    }

    // MARK: - Subviews

    private var audioSummary: String {
        guard let audio = state.audioTelemetry else { return "待上报" }
        switch audio.active_strategy {
        case "MODE_CALL_REDIRECT": return "通话重定向"
        case "TYPE_TELEPHONY": return "蜂窝直连"
        case "INCALL_REDIRECT_COMPAT": return "兼容模式"
        case "AUTO": return "自动"
        default: return audio.active_strategy ?? "—"
        }
    }

    private var nodeSection: some View {
        Section {
            GatewayNodePicker(selection: $nodeSelection, endpoints: configuredEndpoints)
                .disabled(isInCall)
                .onChange(of: nodeSelection) {
                    guard nodeSelection != SharedKeychain.nodeSelection else { return }
                    DialerFeedbackEngine.shared.playSelectionTick()
                    currentProbe = nil
                    nodeReports = []
                    state.setNodeSelection(nodeSelection)
                    nodeSelection = SharedKeychain.nodeSelection
                }
            if !isInCall {
                GatewayEgressRow(endpoints: configuredEndpoints, enabled: state.selectedTab == .gateway)
            }
            DisclosureGroup {
                ForEach(displayedNodes) { item in
                    nodeLatencyRow(item)
                }
                if nodeSelection == .automatic {
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        Task { await refreshNodeProbe() }
                    } label: {
                        Label(isProbingNodes ? "正在测速…" : "测速并优选节点", systemImage: "speedometer")
                    }
                    .disabled(isProbingNodes || isInCall)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: state.serverConnected ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                        .foregroundStyle(state.serverConnected ? Color.green : .orange)
                    Text(currentHost)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("中继节点")
        } footer: {
            if isInCall {
                Text("通话结束后可切换节点。")
            } else if nodeSelection != .automatic {
                Text("只连接所选节点，启动和重连时跳过测速。")
            } else if configuredEndpoints.count < 2 {
                Text("可在「节点地址与证书密钥」中添加另一个节点。")
            } else {
                Text("自动优选按实测延迟选路。选择具体节点后将跳过测速。")
            }
        }
    }

    private var currentHost: String {
        let preferred = nodeSelection == .secondary ? secondaryWSSURL : wssURL
        var current = state.activeServerNodeLabel.isEmpty ? SharedKeychain.compactHostPort(preferred) : state.activeServerNodeLabel
        if let region = SharedKeychain.nodeRegion(for: current) {
            current = "\(region.title) · \(current)"
        }
        return state.serverConnected ? current : "正在连接 · \(current)"
    }

    @ViewBuilder private var pairingActions: some View {
        Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            showQRScanner = true
        } label: {
            Label("扫码配对", systemImage: "qrcode.viewfinder")
        }
        .disabled(isInCall)
        Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            showPairingSheet = true
        } label: {
            Label("输入配对码或从剪贴板导入", systemImage: "key.horizontal.fill")
        }
        .disabled(isInCall)
    }

    private var alertSection: some View {
        Section {
            NavigationLink(value: GatewayDestination.alerts) {
                Label {
                    Text(state.latestAlerts.first?.title ?? "网关告警").lineLimit(2)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Spacer()
                Text("\(state.latestAlerts.count)").foregroundStyle(.secondary)
            }
        }
    }

    private var displayedNodes: [SharedKeychain.HealthNodeProbeReport] {
        if !nodeReports.isEmpty {
            return nodeReports
        }
        return configuredEndpoints.map { ep in
            let base = SharedKeychain.normalizeEnrollServerBaseURL(ep)
            let hp = SharedKeychain.compactHostPort(ep)
            return SharedKeychain.HealthNodeProbeReport(
                baseURL: base,
                hostPort: hp,
                reachable: state.serverConnected && isActiveHost(hp),
                rttMs: nil,
                regionTitle: SharedKeychain.nodeTitle(for: ep),
                peerConnected: false,
                androidOnline: state.androidOnline,
                pushLabel: "",
                errorMessage: nil
            )
        }
    }

    private func isActiveHost(_ hostPort: String) -> Bool {
        guard !hostPort.isEmpty else { return false }
        if nodeSelection != .automatic {
            let pinned = nodeSelection == .primary ? wssURL : secondaryWSSURL
            return SharedKeychain.compactHostPort(pinned).caseInsensitiveCompare(hostPort) == .orderedSame
        }
        if state.activeServerNodeLabel.caseInsensitiveCompare(hostPort) == .orderedSame ||
            state.activeServerNodeLabel.localizedCaseInsensitiveContains("· \(hostPort) (") ||
            state.activeServerNodeLabel.lowercased().hasPrefix(hostPort.lowercased() + " (") {
            return true
        }
        let bestHost = SharedKeychain.compactHostPort(SharedKeychain.lastBestWSSEndpoint)
        if state.activeServerNodeLabel.isEmpty, !bestHost.isEmpty {
            return bestHost.caseInsensitiveCompare(hostPort) == .orderedSame
        }
        return false
    }

    private func nodeLatencyRow(_ item: SharedKeychain.HealthNodeProbeReport) -> some View {
        let active = state.serverConnected && isActiveHost(item.hostPort)
        let status: (symbol: String, tint: Color) = if active {
            ("checkmark.circle.fill", .green)
        } else if item.reachable {
            ("circle.fill", .green.opacity(0.65))
        } else if item.errorMessage != nil {
            ("exclamationmark.circle", .orange)
        } else {
            ("circle", .secondary)
        }
        return HStack(spacing: 10) {
            Image(systemName: status.symbol)
                .font(.system(size: active ? 16 : 9, weight: .semibold))
                .foregroundStyle(status.tint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.regionTitle)
                        .font(.subheadline.weight(active ? .semibold : .regular))
                    if active {
                        Text("当前使用")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    } else if item.peerConnected {
                        Text("已互联")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                if item.regionTitle != item.hostPort {
                    Text(item.hostPort)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if let rtt = item.rttMs {
                Text("\(rtt) ms")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(rtt < 120 ? .green : .secondary)
            } else if let err = item.errorMessage {
                Text("不可达")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .help(err)
            }
        }
        .padding(.vertical, 2)
    }

    private var canProbeNodes: Bool {
        isPaired && !state.isDemoMode && !isInCall &&
            nodeSelection == .automatic && SharedKeychain.nodeSelection == .automatic
    }

    private func refreshNodeProbe() async {
        guard canProbeNodes, !isProbingNodes else { return }
        let probe = UUID()
        currentProbe = probe
        let reports = await SharedKeychain.probeServerHealthNodes(
            wssOrBaseURL: wssURL,
            secondaryWSSOrBaseURL: secondaryWSSURL,
            rootCAPEM: profile?.ca ?? ""
        )
        // The user may have pinned a node or changed credentials while the requests were in flight.
        guard currentProbe == probe else { return }
        currentProbe = nil
        guard canProbeNodes else { return }
        nodeReports = reports

        if let fastest = reports.first(where: { $0.reachable && $0.rttMs != nil }) {
            if !state.serverConnected || !isActiveHost(fastest.hostPort) {
                state.wsClient.reconnectWithUpdatedCredentials()
                bannerMessage = "\(fastest.regionTitle) 延迟最低，正在重新连接…"
            } else {
                bannerMessage = "正在使用延迟最低的节点 · \(fastest.rttMs ?? 0) ms"
            }
        } else if let firstErr = reports.first?.errorMessage {
            bannerMessage = "测速未连通：\(firstErr)"
        }
    }

    private func syncLocalFieldsFromKeychain() {
        let current = GatewayProfile.current
        let node = SharedKeychain.nodeSelection
        if profile != current || nodeSelection != node {
            nodeReports = []
            currentProbe = nil
        }
        if let profile, profile != current, selection == .advanced {
            // Both columns can be active while another gateway gets paired.
            selection = nil
        }
        profile = current
        nodeSelection = node
        selectedMode = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
    }
}

// MARK: - Focused Manual Pairing / Clipboard Import Sheet

private struct ManualPairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: BridgeAppState
    let onPaired: (String) -> Void

    @State private var serverInput: String = ""
    @State private var codeInput: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        importFromClipboard()
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.clipboard.fill")
                                .foregroundStyle(.blue)
                            Text("从剪贴板识别配对链接或配置文件")
                                .fontWeight(.medium)
                        }
                    }
                    .disabled(isSubmitting)
                } footer: {
                    Text("仅在点击此按钮时读取一次剪贴板，支持识别 cellbridge://enroll 配对链接、ios-provision.json 与 credentials.env。")
                }

                Section("手动输入配对码") {
                    TextField("服务器地址 (如 aircall.ezcnet.com:9443)", text: $serverInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("一次性配对码 (CB-XXXX-XXXX-XXXX-XXXX)", text: $codeInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        submitManualPairing()
                    } label: {
                        HStack {
                            Spacer()
                            if isSubmitting {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text("立即配对接入")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isSubmitting || serverInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(state.activeCall != nil || state.callUIManager.hasActiveCall)
            .navigationTitle("配对接入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func submitManualPairing() {
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                try await state.enrollWithPairingCode(serverOrLink: serverInput, code: codeInput)
                isSubmitting = false
                onPaired("配对成功！已自动同步节点与证书")
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func importFromClipboard() {
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else {
            errorMessage = "剪贴板为空"
            return
        }
        if let link = SharedKeychain.extractEmbeddedEnrollLink(from: clip) {
            serverInput = link
            submitManualPairing()
            return
        }
        let parsed = SharedKeychain.parseProvisioningPayload(clip)
        if parsed.hasAnyField {
            state.isDemoMode = false
            SharedKeychain.applyProvisioningBundle(parsed)
            state.wsClient.reconnectWithUpdatedCredentials()
            onPaired("已从剪贴板导入网关配置并重连")
            dismiss()
            return
        }
        errorMessage = "未在剪贴板识别到配对链接或有效配置"
    }
}

// MARK: - Clean Advanced Sub-Page (Nodes, TLS Certificate & E2EE Keys)

private struct AdvancedGatewaySettingsView: View {
    @Bindable var state: BridgeAppState
    let profile: GatewayProfile
    let activeNode: SharedKeychain.NodeSelection
    let onFinish: (String) -> Void

    @State private var primaryHostInput: String
    @State private var secondaryHostInput: String
    @State private var nodeSelection: SharedKeychain.NodeSelection
    @State private var signedJWT: String
    @State private var smsAESKeyB64: String
    @State private var rootCAPEM: String
    @State private var isFetchingCA: Bool = false
    @State private var showRawCAPEM: Bool = false
    @State private var showRawSecrets: Bool = false
    @State private var localStatus: String?

    init(state: BridgeAppState, profile: GatewayProfile, activeNode: SharedKeychain.NodeSelection,
         onFinish: @escaping (String) -> Void) {
        self.state = state
        self.profile = profile
        self.activeNode = activeNode
        self.onFinish = onFinish
        _primaryHostInput = State(initialValue: SharedKeychain.compactHostPort(profile.primary))
        _secondaryHostInput = State(initialValue: SharedKeychain.compactHostPort(profile.secondary))
        _nodeSelection = State(initialValue: activeNode)
        _signedJWT = State(initialValue: profile.jwt)
        _smsAESKeyB64 = State(initialValue: profile.aes)
        _rootCAPEM = State(initialValue: profile.ca)
    }

    private var pinnedCACount: Int { SharedKeychain.parsePEMCertificates(rootCAPEM).count }

    private var caShortFP: String? {
        SharedKeychain.rootCAFingerprintShort(rootCAPEM)
    }

    private var isAESKeyValid: Bool {
        let trimmed = smsAESKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return false }
        return data.count == 32
    }

    private var isJWTPlausible: Bool {
        signedJWT.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").count == 3
    }

    private var primaryEndpoint: String {
        SharedKeychain.endpointForHostInput(primaryHostInput, stored: profile.primary)
    }

    private var secondaryEndpoint: String {
        SharedKeychain.endpointForHostInput(secondaryHostInput, stored: profile.secondary)
    }

    private var endpoints: [String] {
        guard !primaryEndpoint.isEmpty else { return [] }
        return SharedKeychain.buildDistinctWSSEndpoints(primary: primaryEndpoint, secondary: secondaryEndpoint)
    }

    private var hasSecondary: Bool { endpoints.count == 2 }

    private var isInCall: Bool { state.activeCall != nil || state.callUIManager.hasActiveCall }

    private func addressField(_ label: String, input: Binding<String>, placeholder: String) -> some View {
        LabeledContent {
            TextField(placeholder, text: input)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        } label: {
            Text(label).fixedSize(horizontal: true, vertical: false)
        }
    }

    var body: some View {
        Form {
            Section {
                addressField(SharedKeychain.nodeRegion(for: primaryEndpoint)?.title ?? "节点 1",
                             input: $primaryHostInput, placeholder: "域名和端口")
                addressField(SharedKeychain.nodeRegion(for: secondaryEndpoint)?.title ?? "节点 2",
                             input: $secondaryHostInput, placeholder: "域名和端口（可选）")

                GatewayNodePicker(selection: $nodeSelection, endpoints: endpoints)
                    .disabled(isInCall)
            } header: {
                Text("服务器节点地址")
            } footer: {
                if isInCall {
                    Text("通话结束后可保存节点配置。")
                } else if nodeSelection == .secondary && !hasSecondary {
                    Text("原选节点已移除，保存后将固定连接剩余节点。")
                } else {
                    Text("填写域名和端口即可自动补全 WSS 地址。固定节点后，启动和重连时只连接该节点，不测速、不自动切换。")
                }
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(pinnedCACount > 0 ? "已信任自建 Root CA" : "系统默认信任 (支持 Let's Encrypt)")
                            .font(.subheadline.weight(.medium))
                        if let fp = caShortFP {
                            Text("SHA-256 指纹：\(fp)…")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("服务端使用 Let's Encrypt 公网证书时无需配置 CA")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: pinnedCACount > 0 ? "checkmark.shield.fill" : "globe")
                        .foregroundStyle(pinnedCACount > 0 ? .green : .blue)
                }

                Button {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    fetchCAFromConfiguredNodes()
                } label: {
                    HStack(spacing: 8) {
                        if isFetchingCA {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.down.doc.fill")
                        }
                        Text(pinnedCACount > 0 ? "从服务器刷新 Root CA" : "从服务器自动获取 Root CA")
                    }
                }
                .disabled(isFetchingCA)

                if !rootCAPEM.isEmpty {
                    Button("清除自建 CA (改用 Let's Encrypt / 系统证书)", role: .destructive) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        rootCAPEM = ""
                        localStatus = "已清除自建 CA，点击「保存并重连」后生效"
                    }
                }

                DisclosureGroup("手动查看或粘贴 PEM 证书", isExpanded: $showRawCAPEM) {
                    TextEditor(text: $rootCAPEM)
                        .font(.system(.caption2, design: .monospaced))
                        .frame(minHeight: 88, maxHeight: 140)
                }
            } header: {
                Text("TLS 1.3 证书信任")
            }

            Section("设备身份与端到端加密") {
                DisclosureGroup(isExpanded: $showRawSecrets) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Ed25519 设备签名 JWT")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("Header.Payload.Signature", text: $signedJWT)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("AES-256-GCM 推送端到端密钥 (Base64)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("32 字节 Base64 密钥", text: $smsAESKeyB64)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)
                } label: {
                    HStack {
                        Text("配对密钥状态")
                        Spacer()
                        Text(isJWTPlausible && isAESKeyValid ? "JWT 与 AES 正常" : "待完善")
                            .font(.footnote)
                            .foregroundStyle(isJWTPlausible && isAESKeyValid ? .green : .orange)
                    }
                }

                LabeledContent("设备标识") {
                    Text(SharedKeychain.deviceID)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("演示与调试") {
                Toggle(
                    "离线功能演示模式",
                    isOn: Binding(
                        get: { state.isDemoMode },
                        set: { state.setDemoPreviewMode($0) }
                    )
                )
                .disabled(isInCall)
            }

            if let localStatus {
                Section {
                    Text(localStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: activeNode) { _, node in nodeSelection = node }
        .navigationTitle("节点与证书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存并重连") {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    saveChanges()
                }
                .fontWeight(.semibold)
                .disabled(isInCall || isFetchingCA)
            }
        }
    }

    private func fetchCAFromConfiguredNodes() {
        isFetchingCA = true
        localStatus = nil
        let candidates = SharedKeychain.resolvedWSSURLs(
            primary: primaryEndpoint, secondary: secondaryEndpoint, selection: nodeSelection
        )
        Task {
            do {
                let fetched = try await SharedKeychain.fetchServerRootCAPEM(candidates: candidates)
                rootCAPEM = fetched.pem
                localStatus = "已获取 \(fetched.summary)（指纹 \(fetched.sha256Hex.prefix(12))…），点击「保存并重连」即可生效"
            } catch {
                localStatus = "获取失败：\(error.localizedDescription)"
            }
            isFetchingCA = false
        }
    }

    private func saveChanges() {
        guard !isInCall else { return }
        guard profile == .current else {
            onFinish("网关配置已更新，请重新打开后编辑")
            return
        }
        guard !primaryEndpoint.isEmpty else {
            localStatus = "请在第一栏填写有效的节点地址"
            return
        }
        guard secondaryHostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasSecondary else {
            localStatus = "请在第二栏填写不同的有效节点地址，或留空"
            return
        }
        let currentMode = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
        state.isDemoMode = false
        state.saveSettingsAndReconnect(
            wssURL: primaryEndpoint,
            secondaryWSSURL: secondaryEndpoint,
            jwt: signedJWT,
            aesKeyB64: smsAESKeyB64,
            rootCAPEM: rootCAPEM,
            uiMode: currentMode,
            nodeSelection: nodeSelection.available(hasSecondary: hasSecondary)
        )
        onFinish("已保存节点配置并重新连接")
    }
}

// MARK: - QR Scanner Sheet

private struct PairingQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onCodeScanned: (String) -> Void
    @State private var cameraError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                QRScannerRepresentable(onCodeScanned: onCodeScanned, onCameraUnavailable: { msg in
                    cameraError = msg
                })
                .ignoresSafeArea()

                if let cameraError {
                    ContentUnavailableView(
                        "相机不可用",
                        systemImage: "camera.metering.unknown",
                        description: Text(cameraError)
                    )
                    .background(Color(.systemBackground))
                } else {
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(Color.green, lineWidth: 3)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 280, maxHeight: 280)
                        .padding(24)
                        .accessibilityHidden(true)
                }
            }
            .navigationTitle("扫描配对二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    let onCameraUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        let vc = ScannerVC()
        vc.onCodeScanned = onCodeScanned
        vc.onCameraUnavailable = onCameraUnavailable
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {}

    final class ScannerVC: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
        var onCodeScanned: ((String) -> Void)?
        var onCameraUnavailable: ((String) -> Void)?
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "com.cellbridge.pairing-camera", qos: .userInitiated)
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?
        private var didEmit = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let videoDevice = AVCaptureDevice.default(for: .video),
                  let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
                  session.canAddInput(videoInput) else {
                onCameraUnavailable?("当前设备无可用摄像头，请使用配对码方式接入。")
                return
            }
            session.addInput(videoInput)
            let metadataOutput = AVCaptureMetadataOutput()
            guard session.canAddOutput(metadataOutput) else {
                onCameraUnavailable?("无法初始化二维码扫描引擎。")
                return
            }
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
            metadataOutput.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.layer.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer
            let coordinator = AVCaptureDevice.RotationCoordinator(device: videoDevice, previewLayer: layer)
            rotationCoordinator = coordinator
            rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.updatePreviewRotation() }
            }
        }

        private func updatePreviewRotation() {
            guard let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
                  let connection = previewLayer?.connection,
                  connection.isVideoRotationAngleSupported(angle),
                  connection.videoRotationAngle != angle else { return }
            connection.videoRotationAngle = angle
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard previewLayer != nil, !didEmit else { return }
            let captureSession = session
            sessionQueue.async { captureSession.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.layer.bounds
            updatePreviewRotation()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let captureSession = session
            sessionQueue.async { captureSession.stopRunning() }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  obj.type == .qr,
                  let val = obj.stringValue,
                  !val.isEmpty else { return }
            didEmit = true
            // The sheet dismisses on success. Stop on the same serial queue in viewWillDisappear.
            onCodeScanned?(val)
        }
    }
}
